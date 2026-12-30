#!/bin/sh
# Oracle 19c, instance unique, base primaire ARCHIVELOG.
# À planifier sous le compte Oracle, hors des autres travaux sur les journaux.
# Paramètres d'environnement obligatoires :
#   ORACLE_HOME, ORACLE_SID, REDO_DBID, REDO_DEST1, REDO_DEST2
# Destinations : deux répertoires sur deux systèmes de fichiers distincts.
# Réserver les groupes 81, 82 et 83 à ce script.
# Configurer trois groupes existants au minimum. Conserver les mêmes
# paramètres tant qu'un remplacement est en cours.
# REDO_APPLY=1 active les modifications. Par défaut, simulation.
# REDO_SIZE_MIB fixe la taille cible de chaque membre (défaut : 2048).
# REDO_RESERVE_MIB fixe l'espace à préserver par destination (défaut : 4096).
# REDO_SAMPLE_SECONDS fixe la durée du relevé (défaut : 900).
# REDO_MIN_SWITCHES et REDO_MIN_CKPT_MS sont les seuils (défaut : 2 et 1000).
# Une fois le remplacement engagé, les passages suivants le poursuivent
# même si les seuils ne sont plus dépassés. Une seule modification par passage.

set -eu
umask 077
LC_ALL=C
export LC_ALL
unset TWO_TASK LOCAL SQLPATH ORACLE_PATH

: "${ORACLE_HOME:?ORACLE_HOME requis}" "${ORACLE_SID:?ORACLE_SID requis}"
: "${REDO_DBID:?REDO_DBID requis}" "${REDO_DEST1:?REDO_DEST1 requis}"
: "${REDO_DEST2:?REDO_DEST2 requis}"

apply=${REDO_APPLY:-0}
size=${REDO_SIZE_MIB:-2048}
reserve=${REDO_RESERVE_MIB:-4096}
seconds=${REDO_SAMPLE_SECONDS:-900}
switches=${REDO_MIN_SWITCHES:-2}
ckpt_ms=${REDO_MIN_CKPT_MS:-1000}

fail() { printf '%s\n' "$*" >&2; exit 2; }

for number in "$apply" "$size" "$reserve" "$seconds" "$switches" "$ckpt_ms" "$REDO_DBID"; do
    case $number in ''|*[!0-9]*) fail 'Paramètre numérique invalide.' ;; esac
    [ "${#number}" -le 10 ] || fail 'Paramètre numérique trop long.'
done
[ "$apply" -eq 0 ] || [ "$apply" -eq 1 ] || fail 'REDO_APPLY doit valoir 0 ou 1.'
[ "$size" -ge 4 ] && [ "$size" -le 32768 ] || fail 'Taille hors limites (4 à 32768 Mio).'
[ "$reserve" -le 1048576 ] || fail 'Réserve hors limites.'
[ "$seconds" -ge 60 ] && [ "$seconds" -le 3600 ] || fail 'Durée hors limites (60 à 3600 secondes).'
[ "$switches" -gt 0 ] && [ "$ckpt_ms" -gt 0 ] || fail 'Les seuils doivent être positifs.'
case $ORACLE_SID in *[!a-zA-Z0-9_]*) fail 'Identifiant Oracle invalide.' ;; esac

for path in "$REDO_DEST1" "$REDO_DEST2"; do
    case $path in /) fail 'Indiquez un répertoire dédié.' ;; /*) ;; *) fail 'Chemin absolu requis.' ;; esac
    case $path in *[!a-zA-Z0-9_./-]*) fail 'Caractère non pris en charge dans le chemin.' ;; esac
    [ -d "$path" ] || fail "Répertoire absent : $path"
done

# Empêcher les tentatives simultanées de ce script sur la même base.
# Le verrou Oracle survit aux validations implicites des commandes ALTER.
# Le contrôle df est effectué au début de chaque passage.
required_kib=$(awk -v m="$size" -v r="$reserve" 'BEGIN {printf "%.0f", (m+r)*1024}')
check_space() {
    disk1=$(df -Pk "$REDO_DEST1") || return 1
    disk2=$(df -Pk "$REDO_DEST2") || return 1
    dev1=$(printf '%s\n' "$disk1" | awk 'NR==2 {print $1}')
    dev2=$(printf '%s\n' "$disk2" | awk 'NR==2 {print $1}')
    [ -n "$dev1" ] && [ -n "$dev2" ] && [ "$dev1" != "$dev2" ] || return 1
    printf '%s\n%s\n' "$disk1" "$disk2" |
        awk -v need="$required_kib" 'NR==2 || NR==4 {if ($4 ~ /^[0-9]+$/ && $4 >= need) ok++} END {exit ok!=2}'
}
space_ok=0
if check_space; then space_ok=1; fi

printf '%s Base %s, application=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$ORACLE_SID" "$apply"
if ! "$ORACLE_HOME/bin/sqlplus" -L -s / as sysdba <<SQL
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET DEFINE OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
DECLARE
    target_bytes CONSTANT NUMBER := $size * 1048576;
    mib CONSTANT NUMBER := 1048576;
    lock_id NUMBER;
    lock_status PLS_INTEGER;
    managed_count PLS_INTEGER;
    healthy_count PLS_INTEGER;
    old_count PLS_INTEGER;
    group_count PLS_INTEGER;
    candidate PLS_INTEGER;
    bad_count PLS_INTEGER;
    dest1 VARCHAR2(4000);
    dest2 VARCHAR2(4000);
    before_time DATE;
    target_group_count PLS_INTEGER;
    ckpt_before NUMBER;
    ckpt_after NUMBER;
    sync_before NUMBER;
    sync_after NUMBER;
    writes_before NUMBER;
    writes_after NUMBER;
    switches_seen NUMBER;

    PROCEDURE require_supported IS
        n PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO n FROM v\$database
        WHERE dbid = $REDO_DBID AND database_role = 'PRIMARY'
          AND open_mode = 'READ WRITE' AND log_mode = 'ARCHIVELOG';
        IF n <> 1 OR SYS_CONTEXT('USERENV','CON_ID') NOT IN ('0','1') THEN
            raise_application_error(-20001,'Base, rôle ou conteneur incompatible.');
        END IF;
        SELECT COUNT(*) INTO n FROM v\$parameter
        WHERE (name = 'cluster_database' AND value = 'TRUE')
           OR (name = 'dg_broker_start' AND value = 'TRUE')
           OR (name = 'log_archive_config' AND REGEXP_LIKE(value,'DG_CONFIG[[:space:]]*=', 'i'));
        IF n <> 0 THEN
            raise_application_error(-20002,'Configuration RAC ou Data Guard détectée.');
        END IF;
        SELECT COUNT(*) INTO n FROM v\$archive_dest WHERE target = 'STANDBY';
        IF n <> 0 THEN
            raise_application_error(-20003,'Destination de secours détectée.');
        END IF;
        SELECT COUNT(*) INTO n FROM v\$thread WHERE enabled <> 'DISABLED';
        IF n <> 1 THEN
            raise_application_error(-20004,'Un seul fil de journalisation actif est requis.');
        END IF;
    END;

    PROCEDURE get_waits(ckpt OUT NUMBER, sync_us OUT NUMBER, write_us OUT NUMBER) IS
    BEGIN
        SELECT NVL(MAX(CASE WHEN event = 'log file switch (checkpoint incomplete)'
                            THEN time_waited_micro END),0),
               NVL(MAX(CASE WHEN event = 'log file sync'
                            THEN time_waited_micro END),0),
               NVL(MAX(CASE WHEN event = 'log file parallel write'
                            THEN time_waited_micro END),0)
        INTO ckpt, sync_us, write_us
        FROM v\$system_event WHERE con_id = 0;
    END;

    PROCEDURE read_groups IS
    BEGIN
        SELECT COUNT(*),
               COUNT(CASE WHEN group# BETWEEN 81 AND 83 THEN 1 END),
               COUNT(CASE WHEN group# NOT BETWEEN 81 AND 83 THEN 1 END),
               COUNT(CASE WHEN members <> 2 OR bytes > target_bytes
                           OR (group# BETWEEN 81 AND 83 AND bytes <> target_bytes)
                          THEN 1 END)
        INTO group_count, managed_count, old_count, bad_count
        FROM v\$log;

        IF group_count < 3 OR bad_count <> 0 THEN
            raise_application_error(-20005,'Groupes incompatibles avec la taille ou la redondance configurée.');
        END IF;
        SELECT COUNT(*) INTO bad_count FROM v\$logfile
        WHERE group# BETWEEN 81 AND 83 AND type <> 'ONLINE';
        IF bad_count <> 0 THEN
            raise_application_error(-20006,'Numéro réservé déjà utilisé.');
        END IF;
    END;
BEGIN
    require_supported;
    lock_id := DBMS_UTILITY.GET_HASH_VALUE('ORACLE_REDO_AUTO_' || $REDO_DBID, 0, 1073741824);
    lock_status := DBMS_LOCK.REQUEST(lock_id, DBMS_LOCK.X_MODE, 0, FALSE);
    IF lock_status = 1 THEN
        DBMS_OUTPUT.PUT_LINE('Un passage est déjà en cours.');
        RETURN;
    ELSIF lock_status <> 0 THEN
        raise_application_error(-20007,'Verrou indisponible, code ' || lock_status);
    END IF;

    SELECT MAX(CASE WHEN name = 'db_create_online_log_dest_1' THEN RTRIM(value,'/') END),
           MAX(CASE WHEN name = 'db_create_online_log_dest_2' THEN RTRIM(value,'/') END),
           COUNT(CASE WHEN name IN ('db_create_online_log_dest_3','db_create_online_log_dest_4',
                                    'db_create_online_log_dest_5') AND value IS NOT NULL THEN 1 END)
    INTO dest1, dest2, bad_count
    FROM v\$parameter;
    IF dest1 IS NULL OR dest2 IS NULL OR dest1 <> RTRIM('$REDO_DEST1','/')
       OR dest2 <> RTRIM('$REDO_DEST2','/') OR bad_count <> 0 THEN
        raise_application_error(-20008,'Les deux destinations Oracle Managed Files doivent correspondre.');
    END IF;

    read_groups;
    DBMS_OUTPUT.PUT_LINE('Groupes de remplacement présents : ' || managed_count || '/3.');
    IF managed_count = 3 AND old_count = 0 THEN
        DBMS_OUTPUT.PUT_LINE('Configuration cible atteinte.');
        RETURN;
    END IF;

    IF managed_count = 0 THEN
        SELECT COUNT(*) INTO bad_count FROM v\$log WHERE bytes < target_bytes;
        IF bad_count = 0 THEN
            DBMS_OUTPUT.PUT_LINE('Les groupes sont déjà à la taille cible.');
            RETURN;
        END IF;
        before_time := SYSDATE;
        get_waits(ckpt_before,sync_before,writes_before);
        DBMS_SESSION.SLEEP($seconds);
        get_waits(ckpt_after,sync_after,writes_after);
        SELECT COUNT(*) INTO switches_seen FROM v\$log_history
        WHERE first_time > before_time
          AND resetlogs_change# = (SELECT resetlogs_change# FROM v\$database);
        DBMS_OUTPUT.PUT_LINE('Basculements : ' || switches_seen
            || ' | Attentes cumulées sur le relevé en ms, point de contrôle : '
            || ROUND((ckpt_after-ckpt_before)/1000)
            || ', validations : ' || ROUND((sync_after-sync_before)/1000)
            || ', écritures redo : ' || ROUND((writes_after-writes_before)/1000));
        IF switches_seen < $switches OR ckpt_after-ckpt_before < $ckpt_ms*1000 THEN
            DBMS_OUTPUT.PUT_LINE('Seuils de redimensionnement non atteints.');
            RETURN;
        END IF;
    END IF;

    require_supported;
    read_groups;
    SELECT COUNT(*) INTO bad_count FROM v\$archive_dest
    WHERE status IN ('ERROR','FULL','DISABLED','BAD PARAM');
    IF bad_count > 0 THEN
        raise_application_error(-20009,'Vérifier les destinations d''archivage.');
    END IF;

    IF managed_count < 3 THEN
        SELECT MIN(id) INTO candidate
        FROM (SELECT 80 + LEVEL AS id FROM dual CONNECT BY LEVEL <= 3)
        WHERE id NOT IN (SELECT group# FROM v\$logfile);
        IF candidate IS NULL THEN
            raise_application_error(-20010,'Aucun numéro de groupe disponible.');
        END IF;
        IF $space_ok = 0 THEN
            raise_application_error(-20011,'Vérifier l''espace et la séparation des destinations.');
        END IF;
        DBMS_OUTPUT.PUT_LINE('Ajout prévu du groupe ' || candidate || ' à $size Mio par membre.');
        IF $apply = 1 THEN
            EXECUTE IMMEDIATE 'ALTER DATABASE ADD LOGFILE GROUP ' || candidate || ' SIZE $size' || 'M';
            SELECT COUNT(*) INTO target_group_count FROM v\$log
            WHERE group# = candidate AND bytes = target_bytes AND members = 2;
            IF target_group_count <> 1 THEN
                raise_application_error(-20012,'Ajout effectué, configuration inattendue.');
            END IF;
            DBMS_OUTPUT.PUT_LINE('Ajout vérifié.');
        END IF;
    ELSE
        SELECT COUNT(*) INTO healthy_count FROM v\$log l
        WHERE l.group# BETWEEN 81 AND 83
          AND l.status IN ('CURRENT','ACTIVE','INACTIVE')
          AND (SELECT COUNT(*) FROM v\$logfile f
               WHERE f.group# = l.group# AND f.type = 'ONLINE' AND f.status IS NULL) = 2;
        IF healthy_count <> 3 THEN
            DBMS_OUTPUT.PUT_LINE('Attente de la mise en rotation des trois nouveaux groupes.');
            RETURN;
        END IF;
        SELECT MIN(group#) INTO candidate FROM v\$log
        WHERE group# NOT BETWEEN 81 AND 83 AND status = 'INACTIVE' AND archived = 'YES';
        IF candidate IS NULL THEN
            DBMS_OUTPUT.PUT_LINE('Aucun ancien groupe inactif et archivé pour le moment.');
            RETURN;
        END IF;
        DBMS_OUTPUT.PUT_LINE('Retrait prévu du groupe ' || candidate || '.');
        IF $apply = 1 THEN
            EXECUTE IMMEDIATE 'ALTER DATABASE DROP LOGFILE GROUP ' || candidate;
            SELECT COUNT(*) INTO target_group_count FROM v\$log WHERE group# = candidate;
            IF target_group_count <> 0 THEN
                raise_application_error(-20013,'Retrait non confirmé.');
            END IF;
            DBMS_OUTPUT.PUT_LINE('Retrait vérifié.');
        END IF;
    END IF;

    IF $apply = 0 THEN
        DBMS_OUTPUT.PUT_LINE('Simulation : modification non exécutée.');
    END IF;
END;
/
EXIT SUCCESS
SQL
then
    fail 'Passage interrompu. Consulter la sortie Oracle avant le prochain passage.'
fi
