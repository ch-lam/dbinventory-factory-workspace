#!/bin/bash
# =============================================================================
# get_info_oracle_security — collecte sécurité Oracle
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=get_info_oracle_common
source "${SCRIPT_DIR}/get_info_oracle_common.sh"

init_temps sec_parameter sec_network_enc sec_profile sec_default_profile \
           sec_admin_high_privs sec_high_role_privs sec_high_sys_privs    \
           sec_high_tab_privs sec_default_user_pwd sec_usermig            \
           sec_tablespace sec_audit sec_net_enc_audit
rm -f "${LIST_DIR}/error_db.lst"

# Dossier TNS_ADMIN dédié à la mesure du chiffrement réseau (client REJECTED).
net_probe_dir_init
trap 'rm -rf "${NET_PROBE_DIR}"' EXIT

# ── Droit de lecture ──────────────────────────────────────────────────────────
# Tente la lecture en SQL dynamique et intercepte ORA-00942 (objet absent ou non
# visible) et ORA-01031 : la méthode tient aussi sous SELECT ANY DICTIONARY, où
# une vérification par ALL_VIEWS n'est pas fiable. Le bloc n'imprime jamais le
# texte de l'erreur : sql_run relèverait un ORA- en début de ligne. Toute autre
# erreur est relancée et remonte, elle, dans error_db.lst.
# Usage : read_probe <dsn> "<ordre SQL de lecture>" [ordre ALTER SESSION]
# Rend 0 si lisible ; 1 si le droit manque (PROBE_USER = compte connecté) ;
# 2 si la sonde n'a rien rendu (read_ok le consigne).
PROBE_USER=""
read_probe() {
    local dsn=$1 stmt=$2 pre=${3:-} out
    out=$(sql_run "${dsn}" <<SQL | grep '^PROBE:' | head -1 || true
${pre}
SET SERVEROUTPUT ON
DECLARE
  n NUMBER;
BEGIN
  EXECUTE IMMEDIATE '${stmt}' INTO n;
  DBMS_OUTPUT.PUT_LINE('PROBE:OK');
EXCEPTION
  WHEN OTHERS THEN
    IF SQLCODE IN (-942, -1031) THEN
      DBMS_OUTPUT.PUT_LINE('PROBE:NO:' || USER);
    ELSE
      RAISE;
    END IF;
END;
/
SQL
)
    case "${out}" in
        PROBE:OK)   return 0 ;;
        PROBE:NO:*) PROBE_USER="${out#PROBE:NO:}"; return 1 ;;
        *)          return 2 ;;
    esac
}

# Même sonde, avec le message « droit manquant » dans error_db.lst.
# Usage : read_ok <dsn> <objet> <ordre SQL> [ordre ALTER SESSION] [complément]
read_ok() {
    local dsn=$1 obj=$2 stmt=$3 pre=${4:-} extra=${5:-} rc=0
    read_probe "${dsn}" "${stmt}" "${pre}" || rc=$?
    if (( rc == 1 )); then
        log_err "${dsn##*/} : droit manquant sur ${obj} — GRANT SELECT ON ${obj} TO ${PROBE_USER}${extra}"
    elif (( rc == 2 )); then
        log_err "${dsn##*/} : sonde de lecture sans réponse sur ${obj}${extra}"
    fi
    return "${rc}"
}

# ── Collecte par base ─────────────────────────────────────────────────────────
while IFS=';' read -r db_env lic db; do
    # Le filtre en fin de boucle a déjà écarté commentaires et lignes vides : une
    # 3e colonne absente ici ne peut venir que d'une ligne mal formée (un
    # séparateur autre que ';'). L'ignorer en silence, c'est ne jamais collecter
    # la cible et ne jamais l'apprendre — c'est ce qui est arrivé à GINRHU.
    if [[ -z "${db:-}" ]]; then
        log_err "ligne de périmètre mal formée, attendu ENV;LICENCE;EZCONNECT : ${db_env}${lic:+;${lic}}"
        continue
    fi
    log "Connexion : ${db} [${db_env}/${lic}]"

    status_raw=$(status_check "${db}") || { log_err "${db}"; continue; }
    status=$(printf '%s\n' "${status_raw}" | grep -E '^(PRIMARY|PHYSICAL)' | head -1)
    [[ -z "${status}" ]] && { log_err "${db}"; continue; }

    IFS=',' read -r db_role is_cdb db_ver <<< "${status}"
    IS_CDB=$([[ "${is_cdb}" == "YES" ]] && echo "YES" || echo "NO")
    log "  rôle=${db_role} cdb=${IS_CDB} ver=${db_ver}"

    # Standby : aucune collecte sécurité
    [[ "${db_role}" == *STANDBY* ]] && continue

    # ── Paramètres et chiffrement réseau (tous) ───────────────────────────────
    sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_parameter_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||REPLACE(prm.VALUE,'"','')||'","'||prm.name||'"'
FROM v\$parameter prm, v\$database dbs
WHERE  lower(prm.name) IN ('o7_dictionary_accessibility','sec_return_server_release_banner',
       'remote_os_authent','remote_os_roles','os_roles','audit_trail','audit_sys_operations',
       'sec_max_failed_login_attempts','sec_protocol_error_trace_action','resource_limit',
       'sec_case_sensitive_logon','sec_protocol_error_further_action','utl_file_dir','pdb_os_credential')
UNION ALL
SELECT '"'||dbs.NAME||'","'||REPLACE(prm.VALUE,'"','')||'","'||prm.PARAMETER||'"'
FROM v\$option prm, v\$database dbs
WHERE  prm.PARAMETER = 'Unified Auditing'
UNION ALL
SELECT '"'||dbs.NAME||'","4","_sys_logon_delay"' FROM v\$database dbs
WHERE  EXISTS (SELECT 1 FROM v\$parameter WHERE lower(name)='_sys_logon_delay' AND value='4')
UNION ALL
SELECT '"'||dbs.NAME||'","0","_sys_logon_delay"' FROM v\$database dbs
WHERE  NOT EXISTS (SELECT 1 FROM v\$parameter WHERE lower(name)='_sys_logon_delay' AND value='4');
SPOOL OFF
SPOOL ${LIST_DIR}/sec_network_enc_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||NVL(REPLACE(sess.NETWORK_SERVICE_BANNER,' ','_'),'EMPTY')||'"'
FROM   v\$database dbs, v\$session_connect_info sess
WHERE  sess.SID = SYS_CONTEXT('USERENV','SID')
  AND  LOWER(sess.NETWORK_SERVICE_BANNER) LIKE '%encryption%service%adapter%';
SPOOL OFF
SQL

    # ── Clients non chiffrés (bases restées en REQUESTED) ─────────────────────
    # SYSTEM.HIST_SESSION_ENCRYPTION n'existe que sur une base laissée en
    # SQLNET.ENCRYPTION_SERVER=REQUESTED, posée par
    # setup/targets/oracle/ORACLE_network_encryption_audit.sql dans chaque
    # conteneur où arrivent les applications. Sa présence est relevée à part
    # (ligne AUDIT) : c'est elle qui déclare la base en REQUESTED, même vide.
    # Les clients (lignes CLIENT) sont relevés sur 90 jours ; l'ETL n'en juge
    # que 30, comptés depuis la date du snapshot.
    if [[ "${IS_CDB}" == "YES" ]]; then
        enc_audit_cons=$(sql_run "${db}" <<'SQL' | grep '^CON:' | cut -c5- || true
SELECT 'CON:'||c.name
FROM   cdb_tables t, v$containers c
WHERE  c.con_id = t.con_id
  AND  t.owner = 'SYSTEM' AND t.table_name = 'HIST_SESSION_ENCRYPTION';
SQL
)
    else
        enc_audit_cons=$(sql_run "${db}" <<'SQL' | grep '^CON:' | cut -c5- || true
SELECT 'CON:NON CONTAINER' FROM dba_tables
WHERE  owner = 'SYSTEM' AND table_name = 'HIST_SESSION_ENCRYPTION';
SQL
)
    fi
    while IFS= read -r con; do
        [[ -z "${con}" ]] && continue
        log "  suivi des clients non chiffrés : ${con}"
        set_con=""
        [[ "${con}" != "NON CONTAINER" ]] && set_con="ALTER SESSION SET CONTAINER = \"${con}\";"
        sql_run "${db}" <<SQL >> /dev/null
${set_con}
SPOOL ${LIST_DIR}/sec_net_enc_audit_temp.csv APPEND
SELECT '"'||dbs.NAME||'","${con}","AUDIT","","","","","","",""' FROM v\$database dbs;
SPOOL OFF
SQL
        # Les lignes CLIENT demandent le droit sur la table ; la ligne AUDIT, non.
        extra=""
        [[ "${con}" != "NON CONTAINER" ]] && extra=" (conteneur ${con})"
        if read_ok "${db}" "SYSTEM.HIST_SESSION_ENCRYPTION" \
                "select count(*) from system.hist_session_encryption where rownum <= 1" \
                "${set_con}" "${extra}"; then
            sql_run "${db}" <<SQL >> /dev/null
${set_con}
SPOOL ${LIST_DIR}/sec_net_enc_audit_temp.csv APPEND
SELECT '"'||dbs.NAME||'","${con}","CLIENT","'||REPLACE(h.username,'"','')||'","'||
       REPLACE(h.machine,'"','')||'","'||REPLACE(h.program,'"','')||'","'||
       REPLACE(h.osuser,'"','')||'","'||TO_CHAR(h.first_seen,'YYYY-MM-DD HH24:MI:SS')||'","'||
       TO_CHAR(h.last_seen,'YYYY-MM-DD HH24:MI:SS')||'","'||h.logon_count||'"'
FROM   v\$database dbs, system.hist_session_encryption h
WHERE  h.last_seen >= SYSDATE - 90;
SPOOL OFF
SQL
        fi
    done <<< "${enc_audit_cons}"

    # ── Mode de chiffrement réseau, mesuré (client REJECTED) ──────────────────
    # Le mode du serveur n'est lisible d'aucune vue : on le déduit d'une seconde
    # connexion dont le client refuse le chiffrement (voir net_mode_probe). Le
    # résultat est une ligne MODE du CSV du suivi des clients non chiffrés, pour
    # ne pas créer de table de staging : le CSV a dix colonnes, et le mode loge
    # dans `username`, la première colonne libre. pdb_name vaut NON CONTAINER ou
    # CDB. Le db_name est celui des autres lignes (v$database.name).
    net_db_name=$(sql_run "${db}" <<'SQL' | grep '^DBNAME:' | head -1 | cut -c8- || true
SELECT 'DBNAME:'||name FROM v$database;
SQL
)
    if [[ -n "${net_db_name}" ]]; then
        net_mode=$(net_mode_probe "${db}")
        net_scope=$([[ "${IS_CDB}" == "YES" ]] && echo "CDB" || echo "NON CONTAINER")
        printf '"%s","%s","MODE","%s","","","","","",""\n' \
            "${net_db_name}" "${net_scope}" "${net_mode}" >> "${LIST_DIR}/sec_net_enc_audit_temp.csv"
        log "  chiffrement réseau mesuré : ${net_mode}"
    else
        log_err "${db##*/} : mode de chiffrement réseau non mesuré (nom de base illisible)"
    fi

    # ── Profils ───────────────────────────────────────────────────────────────
    if [[ "${IS_CDB}" == "YES" ]]; then
        sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_profile_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||cdb.profile||'","'||cdb.resource_name||'","'||cdb.limit||'"'
FROM   v\$database dbs, cdb_profiles cdb, dba_pdbs pdbs
WHERE  cdb.con_id = pdbs.pdb_id AND cdb.con_id <> 2;
SPOOL OFF
SPOOL ${LIST_DIR}/sec_default_profile_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||cdb.username||'","'||cdb.profile||'","'||cdb.oracle_maintained||'"'
FROM   v\$database dbs, cdb_users cdb, dba_pdbs pdbs
WHERE  cdb.con_id = pdbs.pdb_id AND cdb.con_id <> 2
UNION ALL
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||cdb.NAME||'","'||cdb.profile||'","N"'
FROM   v\$database dbs, cdb_xs_users cdb, dba_pdbs pdbs
WHERE  cdb.con_id = pdbs.pdb_id AND cdb.con_id <> 2 AND cdb.name NOT IN ('XSGUEST');
SPOOL OFF
SPOOL ${LIST_DIR}/sec_usermig_temp.csv APPEND
-- SYS.USER\$MIG : table residuelle de migration contenant des hash de mots de passe
-- au format legacy 10G (DES). Sa presence indique que des comptes ont encore un hash
-- faible actif en parallele du hash moderne, exploitable par brute-force.
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||cdb.OWNER||'","'||cdb.TABLE_NAME||'"'
FROM   v\$database dbs, CDB_TABLES cdb, dba_pdbs pdbs
WHERE  cdb.con_id = pdbs.pdb_id AND cdb.con_id <> 2
  AND  cdb.TABLE_NAME='USER\$MIG' AND cdb.OWNER='SYS';
SPOOL OFF
SQL
    else
        sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_profile_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||prf.profile||'","'||prf.resource_name||'","'||prf.limit||'"'
FROM   v\$database dbs, dba_profiles prf;
SPOOL OFF
SPOOL ${LIST_DIR}/sec_default_profile_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||usr.username||'","'||usr.profile||'","'||
       NVL(usr.oracle_maintained,'NA')||'"'
FROM   v\$database dbs, dba_users usr;
SPOOL OFF
SPOOL ${LIST_DIR}/sec_usermig_temp.csv APPEND
-- SYS.USER\$MIG : table residuelle de migration contenant des hash de mots de passe
-- au format legacy 10G (DES). Sa presence indique que des comptes ont encore un hash
-- faible actif en parallele du hash moderne, exploitable par brute-force.
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||tbs.OWNER||'","'||tbs.TABLE_NAME||'"'
FROM   v\$database dbs, DBA_TABLES tbs
WHERE  tbs.TABLE_NAME='USER\$MIG' AND tbs.OWNER='SYS';
SPOOL OFF
SQL
    fi

    # ── Privilèges élevés ─────────────────────────────────────────────────────
    sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_admin_high_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pwd.username||'"' FROM v\$database dbs, v\$pwfile_users pwd ORDER BY 1;
SPOOL OFF
SQL

    if [[ "${IS_CDB}" == "YES" ]]; then
        sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_high_role_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||r.grantee||'","'||r.granted_role||'"'
FROM   v\$database dbs, cdb_role_privs r, dba_pdbs pdbs
WHERE  r.con_id = pdbs.pdb_id AND r.con_id <> 2
  AND  r.GRANTED_ROLE IN ('DELETE_CATALOG_ROLE','SELECT_CATALOG_ROLE','EXECUTE_CATALOG_ROLE','DBA',
       'GSMUSER_ROLE','GSMADMIN_ROLE');
SPOOL OFF
SPOOL ${LIST_DIR}/sec_high_sys_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||p.grantee||'","'||p.privilege||'"'
FROM   v\$database dbs, cdb_sys_privs p, dba_pdbs pdbs
WHERE  p.con_id = pdbs.pdb_id AND p.con_id <> 2
  AND  p.privilege IN ('SELECT ANY DICTIONARY','SELECT ANY TABLE','AUDIT SYSTEM',
       'EXEMPT ACCESS POLICY','BECOME USER','CREATE_PROCEDURE','ALTER SYSTEM',
       'CREATE ANY LIBRARY','CREATE LIBRARY','GRANT ANY OBJECT PRIVILEGE',
       'GRANT ANY ROLE','GRANT ANY PRIVILEGE','CREATE EXTERNAL JOB');
SPOOL OFF
SPOOL ${LIST_DIR}/sec_high_tab_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||p.grantee||'","'||p.TABLE_NAME||'"'
FROM   v\$database dbs, cdb_tab_privs p, dba_pdbs pdbs
WHERE  p.con_id = pdbs.pdb_id AND p.con_id <> 2
  AND  p.grantee = 'PUBLIC' AND p.privilege = 'EXECUTE'
  AND  p.TABLE_NAME IN ('UTL_FILE','UTL_INADDR','UTL_MAIL','UTL_SMTP','UTL_HTTP',
       'UTL_ORAMTS','UTL_DBWS','HTTPURITYPE','DBMS_SYS_SQL','DBMS_BACKUP_RESTORE',
       'DBMS_AQADM_SYSCALLS','DBMS_REPCAT_SQL_UTL','INITJVMAUX','DBMS_STREAMS_ADM_UTL',
       'DBMS_AQADM_SYS','DBMS_STREAMS_RPC','DBMS_PRVTAQIM','LTADM','WWV_DBMS_SQL',
       'WWV_EXECUTE_IMMEDIATE','DBMS_IJOB','DBMS_FILE_TRANSFER')
UNION ALL
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||p.TABLE_NAME||'","'||p.PRIVILEGE||' TO '||p.grantee||'"'
FROM   v\$database dbs, cdb_tab_privs p, dba_pdbs pdbs
WHERE  p.con_id = pdbs.pdb_id AND p.con_id <> 2
  AND  p.grantee = 'PUBLIC' AND p.PRIVILEGE = 'INHERIT PRIVILEGES' AND p.TABLE_NAME = p.GRANTOR;
SPOOL OFF
SQL
        if read_ok "${db}" "SYS.DBA_USERS_WITH_DEFPWD" "select count(*) from sys.dba_users_with_defpwd where rownum <= 1"; then
            sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_default_user_pwd_temp.csv APPEND
SELECT '"'||dbs.NAME||'","CONTAINER","'||usr.USERNAME||'"'
FROM   v\$database dbs, SYS.DBA_USERS_WITH_DEFPWD usr WHERE USERNAME NOT LIKE '%XS\$NULL%';
SPOOL OFF
SQL
        fi
    else
        sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_high_role_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||r.grantee||'","'||r.GRANTED_ROLE||'"'
FROM   v\$database dbs, dba_role_privs r
WHERE  r.GRANTED_ROLE IN ('DELETE_CATALOG_ROLE','SELECT_CATALOG_ROLE','EXECUTE_CATALOG_ROLE','DBA',
       'GSMUSER_ROLE','GSMADMIN_ROLE');
SPOOL OFF
SPOOL ${LIST_DIR}/sec_high_sys_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||p.grantee||'","'||p.privilege||'"'
FROM   v\$database dbs, dba_sys_privs p
WHERE  p.privilege IN ('SELECT ANY DICTIONARY','SELECT ANY TABLE','AUDIT SYSTEM',
       'EXEMPT ACCESS POLICY','BECOME USER','CREATE_PROCEDURE','ALTER SYSTEM',
       'CREATE ANY LIBRARY','CREATE LIBRARY','GRANT ANY OBJECT PRIVILEGE',
       'GRANT ANY ROLE','GRANT ANY PRIVILEGE','CREATE EXTERNAL JOB');
SPOOL OFF
SPOOL ${LIST_DIR}/sec_high_tab_privs_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||p.grantee||'","'||p.TABLE_NAME||'"'
FROM   v\$database dbs, dba_tab_privs p
WHERE  p.grantee = 'PUBLIC' AND p.privilege = 'EXECUTE'
  AND  p.TABLE_NAME IN ('UTL_FILE','UTL_INADDR','UTL_MAIL','UTL_SMTP','UTL_HTTP',
       'UTL_ORAMTS','UTL_DBWS','HTTPURITYPE','DBMS_SYS_SQL','DBMS_BACKUP_RESTORE',
       'DBMS_AQADM_SYSCALLS','DBMS_REPCAT_SQL_UTL','INITJVMAUX','DBMS_STREAMS_ADM_UTL',
       'DBMS_AQADM_SYS','DBMS_STREAMS_RPC','DBMS_PRVTAQIM','LTADM','WWV_DBMS_SQL',
       'WWV_EXECUTE_IMMEDIATE','DBMS_IJOB','DBMS_FILE_TRANSFER')
UNION ALL
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||p.TABLE_NAME||'","'||p.PRIVILEGE||' TO '||p.grantee||'"'
FROM   v\$database dbs, dba_tab_privs p
WHERE  p.grantee = 'PUBLIC' AND p.PRIVILEGE = 'INHERIT PRIVILEGES' AND p.TABLE_NAME = p.GRANTOR;
SPOOL OFF
SQL
        if read_ok "${db}" "SYS.DBA_USERS_WITH_DEFPWD" "select count(*) from sys.dba_users_with_defpwd where rownum <= 1"; then
            sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_default_user_pwd_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||usr.USERNAME||'"'
FROM   v\$database dbs, SYS.DBA_USERS_WITH_DEFPWD usr WHERE USERNAME NOT LIKE '%XS\$NULL%';
SPOOL OFF
SQL
        fi
    fi

    # ── Tablespaces chiffrés (primaire uniquement) ────────────────────────────
    if [[ "${IS_CDB}" == "YES" ]]; then
        sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_tablespace_temp.csv APPEND
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","'||ts.tablespace_name||'","'||ts.encrypted||'"'
FROM   v\$database dbs, cdb_tablespaces ts, dba_pdbs pdbs
WHERE  ts.con_id = pdbs.pdb_id AND ts.con_id <> 2;
SPOOL OFF
SQL
    else
        sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_tablespace_temp.csv APPEND
SELECT '"'||dbs.NAME||'","NON CONTAINER","'||ts.tablespace_name||'","'||ts.encrypted||'"'
FROM   v\$database dbs, dba_tablespaces ts;
SPOOL OFF
SQL
    fi

    # ── Audit (12c+ : politique unifiée / 11g : audit classique) ─────────────
    if [[ "${db_ver}" -ge 12 ]]; then
        if [[ "${IS_CDB}" == "YES" ]]; then
            if read_ok "${db}" "SYS.AUDIT_UNIFIED_ENABLED_POLICIES" \
                "select count(*) from containers(\"SYS\".\"AUDIT_UNIFIED_ENABLED_POLICIES\") where rownum <= 1"; then
                sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_audit_temp.csv APPEND
SELECT '"'||dbs.name||'","'||pol.PDB_NAME||'","ORA_CIS_RECOMMENDATIONS","1"'
FROM   (SELECT pdbs.PDB_NAME FROM CONTAINERS ("SYS"."AUDIT_UNIFIED_ENABLED_POLICIES") pol, dba_pdbs pdbs
        WHERE pol.con_id = pdbs.pdb_id AND pol.con_id <> 2
          AND pol.POLICY_NAME = 'ORA_CIS_RECOMMENDATIONS') pol, v\$database dbs
UNION
SELECT '"'||dbs.NAME||'","'||pdbs.pdb_name||'","ORA_CIS_RECOMMENDATIONS","0"'
FROM   v\$database dbs, dba_pdbs pdbs
WHERE  pdbs.pdb_name NOT IN
       (SELECT pdbs2.PDB_NAME FROM CONTAINERS ("SYS"."AUDIT_UNIFIED_ENABLED_POLICIES") pol, dba_pdbs pdbs2
        WHERE pol.con_id = pdbs2.pdb_id AND pol.con_id <> 2
          AND pol.POLICY_NAME = 'ORA_CIS_RECOMMENDATIONS')
  AND  pdbs.STATUS = 'NORMAL' AND pdbs.con_id <> 2;
SPOOL OFF
SQL
            fi
        else
            if read_ok "${db}" "SYS.AUDIT_UNIFIED_ENABLED_POLICIES" \
                "select count(*) from sys.audit_unified_enabled_policies where rownum <= 1"; then
                sql_run "${db}" <<SQL >> /dev/null
SPOOL ${LIST_DIR}/sec_audit_temp.csv APPEND
SELECT '"'||(SELECT name FROM v\$database)||'","NON CONTAINER","ORA_CIS_RECOMMENDATIONS","'||
       (SELECT COUNT(*) FROM SYS.AUDIT_UNIFIED_ENABLED_POLICIES WHERE POLICY_NAME='ORA_CIS_RECOMMENDATIONS')||'"'
FROM dual;
SPOOL OFF
SQL
            fi
        fi
    else
        # 11g : audit classique
        sql_run "${db}" <<'SQL' >> /dev/null
SPOOL ${LIST_DIR}/sec_audit_temp.csv APPEND
SELECT '"'||dbs.name||'","NON CONTAINER","'||opt.AUDIT_OPTION||'","'||
       CASE WHEN cnt.CNT > 0 THEN '1' ELSE '0' END||'"'
FROM   v$database dbs,
       (SELECT 'USER' AO FROM dual UNION ALL SELECT 'ROLE' FROM dual
        UNION ALL SELECT 'SYSTEM GRANT' FROM dual UNION ALL SELECT 'PROFILE' FROM dual
        UNION ALL SELECT 'DATABASE LINK' FROM dual UNION ALL SELECT 'ALTER SYSTEM' FROM dual
        UNION ALL SELECT 'CREATE SESSION' FROM dual UNION ALL SELECT 'TRIGGER' FROM dual) opt,
       (SELECT AUDIT_OPTION, COUNT(*) CNT FROM DBA_STMT_AUDIT_OPTS
        WHERE USER_NAME IS NULL AND PROXY_NAME IS NULL
          AND SUCCESS='BY ACCESS' AND FAILURE='BY ACCESS'
        GROUP BY AUDIT_OPTION) cnt
WHERE  cnt.AUDIT_OPTION(+) = opt.AO;
SPOOL OFF
SQL
    fi

done < <(grep -v '^\s*#' "${LIST_FILE}" | grep -v '^\s*$' | sort -u)

# ── Finalisation ──────────────────────────────────────────────────────────────
log "Finalisation..."
finalize_lst "${LIST_DIR}/sec_parameter_temp.csv"        "${LIST_DIR}/oracle_security_parameter.csv"
finalize_lst "${LIST_DIR}/sec_network_enc_temp.csv"      "${LIST_DIR}/oracle_sec_network_encryption.csv"
finalize_lst "${LIST_DIR}/sec_net_enc_audit_temp.csv"    "${LIST_DIR}/oracle_sec_net_enc_audit.csv"
finalize_lst "${LIST_DIR}/sec_profile_temp.csv"          "${LIST_DIR}/oracle_security_profile.csv"
finalize_lst "${LIST_DIR}/sec_default_profile_temp.csv"  "${LIST_DIR}/oracle_sec_default_profile.csv"
finalize_lst "${LIST_DIR}/sec_usermig_temp.csv"          "${LIST_DIR}/oracle_sec_usermig_tbl_exist.csv"
finalize_lst "${LIST_DIR}/sec_admin_high_privs_temp.csv" "${LIST_DIR}/oracle_sec_admin_high_privs.csv"
finalize_lst "${LIST_DIR}/sec_high_role_privs_temp.csv"  "${LIST_DIR}/oracle_sec_high_role_privs.csv"
finalize_lst "${LIST_DIR}/sec_high_sys_privs_temp.csv"   "${LIST_DIR}/oracle_sec_high_sys_privs.csv"
finalize_lst "${LIST_DIR}/sec_high_tab_privs_temp.csv"   "${LIST_DIR}/oracle_sec_high_tab_privs.csv"
finalize_lst "${LIST_DIR}/sec_default_user_pwd_temp.csv" "${LIST_DIR}/oracle_sec_default_user_pwd.csv"
finalize_lst "${LIST_DIR}/sec_tablespace_temp.csv"       "${LIST_DIR}/oracle_security_tablespace.csv"
finalize_lst "${LIST_DIR}/sec_audit_temp.csv"            "${LIST_DIR}/oracle_security_audit_enable.csv"

report_errors "Oracle inventory (sécurité): erreurs de connexion"
log "Terminé."
