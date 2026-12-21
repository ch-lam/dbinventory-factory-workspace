#!/bin/bash
# =============================================================================
# load_info_oracle  –  Charge les fichiers .csv Oracle dans Oracle via SQLcl
#
# Prérequis : SQLcl 22.x+  (commande : sql)
#
# Les fichiers .csv sont produits par get_info avec les colonnes dans l'ordre
# des tables Oracle (chargement positionnel, sans header).
# Format configuré une fois via SET LOADFORMAT ; commandes LOAD simples ensuite.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Cible SQLcl ───────────────────────────────────────────────────────────────
# Base visée : DBINVENTORY_TARGET (prod par defaut, ou test) avec les secrets du
# .env, ou DBINVENTORY_CONN_NAME pour une connexion SQLcl nommee. C'est ce qui
# permet de charger un jeu de donnees de demonstration dans une autre base sans
# toucher au staging du dev, que cette machine ne peut pas recollecter -- le
# chargement commence par TRUNCATE. Voir _dbinventory_env.sh.
source "${SCRIPT_DIR}/_dbinventory_env.sh"
dbinv_sqlcl_args
# Archive par passage et purge à 30 jours (#24).
source "${SCRIPT_DIR}/_collect_archive.sh"
# Refus d'un passage RETIRED avant le TRUNCATE (#24).
source "${SCRIPT_DIR}/_collect_guard.sh"

# Les LOAD lisent ../collect en chemin RELATIF, que SQLcl resout depuis son
# repertoire courant. Sous cron ce n'est pas bin/ : on s'y place. Un chemin
# absolu ne conviendrait pas sous Git Bash, ou SQLcl est un binaire Windows qui
# ne sait pas lire /g/...
cd "${SCRIPT_DIR}"

MAIL_TO="lambert.christophe@chl.lu"


# ── Log ───────────────────────────────────────────────────────────────────────
LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/load_oracle_$(date '+%Y%m%d_%H%M%S').log"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

# Mail d'erreur de tous les échecs du loader, refus du garde-fou compris :
# défini avant lui.
send_error_mail() {
    local subject="$1" body="$2"
    mailx -s "${subject}" "${MAIL_TO}" <<EOF
${body}

Log complet : ${LOG_FILE}
EOF
}

# Parse le log SQLcl et reporte les erreurs par fichier CSV.
# Utilise les lignes de synthèse SQLcl (WARNING / #INFO rows in error / ORA-).
# Retourne 1 si au moins une erreur détectée.
parse_load_log() {
    local log="$1"
    local current_csv="" rows_in_error="" ora_error="" files_in_error=0

    while IFS= read -r line; do
        case "${line}" in
            "-- LOADING: "*)
                current_csv="${line#-- LOADING: }"
                rows_in_error=""
                ora_error=""
                ;;
            "#INFO Number of rows in error: "*)
                rows_in_error="${line#*: }"
                ;;
            "#ERROR ORA-"*)
                [[ -z "${ora_error}" ]] && ora_error="${line#"#ERROR "}"
                ;;
            "WARNING: Processed with errors")
                log "  [ERREUR] ${current_csv} — ${rows_in_error} ligne(s) en erreur"
                [[ -n "${ora_error}" ]] && log "           ${ora_error}"
                (( files_in_error++ )) || true
                ;;
        esac
    done < "${log}"

    if [[ "${files_in_error}" -gt 0 ]]; then
        log "Total : ${files_in_error} fichier(s) en erreur — voir ${log}"
        return 1
    else
        log "Chargement OK — aucune erreur détectée."
    fi
}

# =============================================================================
# Session SQLcl unique : TRUNCATE + LOAD
# =============================================================================
log "Chargement des fichiers .csv Oracle dans Oracle..."
log "Log : ${LOG_FILE}"

# Un passage retiré (RETIRED) est refusé ICI, avant toute écriture : le TRUNCATE
# ci-dessous est du DDL, validé même si register_from_staging refuse ensuite le
# passage (ORA-20803), et le staging resterait vide. Code 3 : refus, 1 : journal
# illisible ; dans les deux cas rien n'est écrit (_collect_guard.sh), et le mail
# d'erreur part comme pour les autres échecs. Le message du garde-fou va dans
# LOG_FILE, que le mail cite. Un mail qui ne part pas (pas de mailx) ne change
# pas le code de sortie.
GUARD_RC=0
GUARD_OUT="$(collect_guard oracle 2>&1)" || GUARD_RC=$?
printf '%s\n' "${GUARD_OUT}"
if [[ "${GUARD_RC}" -ne 0 ]]; then
    printf '%s\n' "${GUARD_OUT}" > "${LOG_FILE}"
    send_error_mail "dbInventory Oracle — $(collect_guard_subject "${GUARD_RC}")" "${GUARD_OUT}" || true
    exit "${GUARD_RC}"
fi

# Métadonnées du passage (#24), écrites par get_info_oracle_all.sh. Une archive
# d'avant #24, ou un collecteur lancé seul, n'en a pas : un fichier vide les
# remplace, parce que le LOAD est inconditionnel, et le passage est enregistré
# avec le collect_id lu dans le staging (pkg_dbinv_collect_run.register_from_staging).
if [[ ! -f ../collect/oracle_collect_run.csv ]]; then
    log "Pas de métadonnées de passage (../collect/oracle_collect_run.csv) : passage enregistré sans elles."
    : > ../collect/oracle_collect_run.csv
fi

SQLCL_EXIT=0
sql "${SQLCL_ARGS[@]}" <<'SQLCL_SESSION' 2>&1 | tee "${LOG_FILE}" || SQLCL_EXIT="${PIPESTATUS[0]}"
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET FEEDBACK OFF
SET ECHO     OFF

ALTER SESSION SET NLS_DATE_FORMAT      = 'YYYY-MM-DD HH24:MI:SS';
ALTER SESSION SET NLS_TIMESTAMP_FORMAT = 'YYYY-MM-DD HH24:MI:SS.FF';

-- ===========================================================================
-- TRUNCATE des tables de staging  (DDL – auto-commit Oracle)
-- ===========================================================================
TRUNCATE TABLE oracle_hosts;
TRUNCATE TABLE oracle_users;
TRUNCATE TABLE oracle_services;
TRUNCATE TABLE oracle_pdbs;
TRUNCATE TABLE oracle_databases;
TRUNCATE TABLE oracle_dataguard;
TRUNCATE TABLE oracle_psu;
TRUNCATE TABLE oracle_lms;
TRUNCATE TABLE oracle_client_version;
TRUNCATE TABLE oracle_backup;
TRUNCATE TABLE oracle_sec_admin_high_privs;
TRUNCATE TABLE oracle_security_audit_enable;
TRUNCATE TABLE oracle_sec_default_profile;
TRUNCATE TABLE oracle_sec_default_user_pwd;
TRUNCATE TABLE oracle_sec_high_role_privs;
TRUNCATE TABLE oracle_sec_high_sys_privs;
TRUNCATE TABLE oracle_sec_high_tab_privs;
TRUNCATE TABLE oracle_sec_network_encryption;
TRUNCATE TABLE oracle_sec_net_enc_audit;
TRUNCATE TABLE oracle_security_parameter;
TRUNCATE TABLE oracle_security_profile;
TRUNCATE TABLE oracle_security_tablespace;
TRUNCATE TABLE oracle_sec_usermig_tbl_exist;
TRUNCATE TABLE oracle_size_usage;
TRUNCATE TABLE oracle_size_usage_seg;
TRUNCATE TABLE oracle_collect_run;

-- ===========================================================================
-- SQLcl : configuration du format de chargement
-- ===========================================================================
SET LOADFORMAT CSV
SET LOADFORMAT COLUMN_NAMES OFF
SET LOADFORMAT DELIMITER ,
SET LOADFORMAT ENCLOSURES "
SET LOAD SCAN_ROWS 0
SET LOAD ERRORS UNLIMITED
SET LOAD BATCHES_PER_COMMIT 0
SET LOAD COMMIT OFF
-- oracle_backup.start_time/end_time sont des TIMESTAMP : sans ce format, SQLcl
-- retombe sur NLS_TIMESTAMP_FORMAT (…SS.FF) et rejette les valeurs sans fraction
-- de seconde (GDK-05040). Aucune autre table Oracle ne charge de timestamp
-- depuis le CSV (leur date_value est en dernière position, avec un DEFAULT).
SET LOAD TIMESTAMP_FORMAT YYYY-MM-DD HH24:MI:SS

-- ===========================================================================
-- ORACLE – Inventaire
-- ===========================================================================

PROMPT -- LOADING: ../collect/oracle_hosts.csv
LOAD oracle_hosts ../collect/oracle_hosts.csv
PROMPT -- LOADING: ../collect/oracle_users.csv
LOAD oracle_users ../collect/oracle_users.csv
PROMPT -- LOADING: ../collect/oracle_services.csv
LOAD oracle_services ../collect/oracle_services.csv
PROMPT -- LOADING: ../collect/oracle_pdbs.csv
LOAD oracle_pdbs ../collect/oracle_pdbs.csv
PROMPT -- LOADING: ../collect/oracle_databases.csv
LOAD oracle_databases ../collect/oracle_databases.csv
PROMPT -- LOADING: ../collect/oracle_dataguard.csv
LOAD oracle_dataguard ../collect/oracle_dataguard.csv
PROMPT -- LOADING: ../collect/oracle_psu.csv
LOAD oracle_psu ../collect/oracle_psu.csv
PROMPT -- LOADING: ../collect/oracle_lms.csv
LOAD oracle_lms ../collect/oracle_lms.csv
PROMPT -- LOADING: ../collect/oracle_client_version.csv
LOAD oracle_client_version ../collect/oracle_client_version.csv
PROMPT -- LOADING: ../collect/oracle_backup.csv
LOAD oracle_backup ../collect/oracle_backup.csv

-- ===========================================================================
-- ORACLE – Sécurité
-- ===========================================================================

PROMPT -- LOADING: ../collect/oracle_sec_admin_high_privs.csv
LOAD oracle_sec_admin_high_privs ../collect/oracle_sec_admin_high_privs.csv
PROMPT -- LOADING: ../collect/oracle_sec_default_user_pwd.csv
LOAD oracle_sec_default_user_pwd ../collect/oracle_sec_default_user_pwd.csv
PROMPT -- LOADING: ../collect/oracle_sec_high_role_privs.csv
LOAD oracle_sec_high_role_privs ../collect/oracle_sec_high_role_privs.csv
PROMPT -- LOADING: ../collect/oracle_sec_high_sys_privs.csv
LOAD oracle_sec_high_sys_privs ../collect/oracle_sec_high_sys_privs.csv
PROMPT -- LOADING: ../collect/oracle_sec_high_tab_privs.csv
LOAD oracle_sec_high_tab_privs ../collect/oracle_sec_high_tab_privs.csv
PROMPT -- LOADING: ../collect/oracle_security_profile.csv
LOAD oracle_security_profile ../collect/oracle_security_profile.csv
PROMPT -- LOADING: ../collect/oracle_sec_default_profile.csv
LOAD oracle_sec_default_profile ../collect/oracle_sec_default_profile.csv
PROMPT -- LOADING: ../collect/oracle_security_parameter.csv
LOAD oracle_security_parameter ../collect/oracle_security_parameter.csv
PROMPT -- LOADING: ../collect/oracle_security_audit_enable.csv
LOAD oracle_security_audit_enable ../collect/oracle_security_audit_enable.csv
PROMPT -- LOADING: ../collect/oracle_security_tablespace.csv
LOAD oracle_security_tablespace ../collect/oracle_security_tablespace.csv
PROMPT -- LOADING: ../collect/oracle_sec_usermig_tbl_exist.csv
LOAD oracle_sec_usermig_tbl_exist ../collect/oracle_sec_usermig_tbl_exist.csv
PROMPT -- LOADING: ../collect/oracle_sec_network_encryption.csv
LOAD oracle_sec_network_encryption ../collect/oracle_sec_network_encryption.csv
PROMPT -- LOADING: ../collect/oracle_sec_net_enc_audit.csv
LOAD oracle_sec_net_enc_audit ../collect/oracle_sec_net_enc_audit.csv

-- ===========================================================================
-- ORACLE – Capacity Planning
-- ===========================================================================

PROMPT -- LOADING: ../collect/oracle_size_usage.csv
LOAD oracle_size_usage ../collect/oracle_size_usage.csv
PROMPT -- LOADING: ../collect/oracle_size_usage_seg.csv
LOAD oracle_size_usage_seg ../collect/oracle_size_usage_seg.csv
-- Plus de métriques CPU/mémoire : elles venaient d'AWR (Diagnostics Pack), non
-- licenciable sur les Standard Edition 2 du parc. Voir get_info_oracle.sh.

-- ===========================================================================
-- Journal des passages (#24) : métadonnées du passage, puis enregistrement.
-- Dans la même transaction que les LOAD : un échec annule les deux.
-- ===========================================================================
PROMPT -- LOADING: ../collect/oracle_collect_run.csv
LOAD oracle_collect_run ../collect/oracle_collect_run.csv

SET SERVEROUTPUT ON
DECLARE
   l_collect_id varchar2(32);
BEGIN
   l_collect_id := pkg_dbinv_collect_run.register_from_staging('ORACLE');
   dbms_output.put_line('COLLECT_RUN_ID=' || l_collect_id);
END;
/

-- Commit final pour valider tous les chargements et le journal
COMMIT;
EXIT;
SQLCL_SESSION


# =============================================================================
# Analyse du log
# =============================================================================
log "Analyse du log de chargement..."

if [[ "${SQLCL_EXIT}" -ne 0 ]]; then
    log "SQLcl a terminé avec une erreur (code ${SQLCL_EXIT}) — voir ${LOG_FILE}"
    send_error_mail "dbInventory Oracle — erreur SQLcl (code ${SQLCL_EXIT})" \
        "$(grep -E 'ORA-[0-9]+|Error report' "${LOG_FILE}" | head -20)"
    exit 1
fi

parse_load_log "${LOG_FILE}" || {
    send_error_mail "dbInventory Oracle — erreurs de chargement" \
        "$(grep -E '^-- LOADING:|WARNING:|#INFO Number of rows in error' "${LOG_FILE}" | grep -A1 'WARNING')"
    exit 1
}

# =============================================================================
# Archivage des fichiers .csv Oracle (#24)
# =============================================================================
# Le passage chargé : celui que le journal vient d'enregistrer LOADED.
COLLECT_RUN_ID="$(tr -d '\r' < "${LOG_FILE}" | sed -n 's/^COLLECT_RUN_ID=//p' | tail -1)"
log "Passage chargé : ${COLLECT_RUN_ID:-aucun collect_id dans le staging}"

# Desactive (DBINVENTORY_ARCHIVE=0) par les chargements de test, qui relisent
# les CSV que le chargement de production a deja archives, et par le retour
# arriere, qui recharge une archive : le passage est enregistre quand meme.
if [[ "${DBINVENTORY_ARCHIVE:-1}" == "1" ]]; then
    archive_run oracle "${COLLECT_RUN_ID}" 'oracle_*.csv'
    purge_archives oracle "${COLLECT_RUN_ID}"
fi
log "Chargement terminé."
