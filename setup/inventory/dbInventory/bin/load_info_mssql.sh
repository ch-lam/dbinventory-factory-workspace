#!/bin/bash
# =============================================================================
# load_info_mssql  –  Charge les fichiers .csv MSSQL dans Oracle via SQLcl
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
LOG_FILE="${LOG_DIR}/load_mssql_$(date '+%Y%m%d_%H%M%S').log"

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
log "Chargement des fichiers .csv MSSQL dans Oracle..."
log "Log : ${LOG_FILE}"

# Un passage retiré (RETIRED) est refusé ICI, avant toute écriture : le TRUNCATE
# ci-dessous est du DDL, validé même si register_from_staging refuse ensuite le
# passage (ORA-20803), et le staging resterait vide. Code 3 : refus, 1 : journal
# illisible ; dans les deux cas rien n'est écrit (_collect_guard.sh), et le mail
# d'erreur part comme pour les autres échecs. Le message du garde-fou va dans
# LOG_FILE, que le mail cite. Un mail qui ne part pas (pas de mailx) ne change
# pas le code de sortie.
GUARD_RC=0
GUARD_OUT="$(collect_guard mssql 2>&1)" || GUARD_RC=$?
printf '%s\n' "${GUARD_OUT}"
if [[ "${GUARD_RC}" -ne 0 ]]; then
    printf '%s\n' "${GUARD_OUT}" > "${LOG_FILE}"
    send_error_mail "dbInventory MSSQL — $(collect_guard_subject "${GUARD_RC}")" "${GUARD_OUT}" || true
    exit "${GUARD_RC}"
fi

# Métadonnées du passage (#24), écrites par get_info_mssql_all.sh. Une archive
# d'avant #24, ou un collecteur lancé seul, n'en a pas : un fichier vide les
# remplace, parce que le LOAD est inconditionnel, et le passage est enregistré
# avec le collect_id lu dans le staging (pkg_dbinv_collect_run.register_from_staging).
if [[ ! -f ../collect/mssql_collect_run.csv ]]; then
    log "Pas de métadonnées de passage (../collect/mssql_collect_run.csv) : passage enregistré sans elles."
    : > ../collect/mssql_collect_run.csv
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
TRUNCATE TABLE mssql_hosts;
TRUNCATE TABLE mssql_databases;
TRUNCATE TABLE mssql_backup;
TRUNCATE TABLE mssql_files;
TRUNCATE TABLE mssql_logins;
TRUNCATE TABLE mssql_loginwoperm;
TRUNCATE TABLE mssql_users;
TRUNCATE TABLE mssql_validatelogin;
TRUNCATE TABLE mssql_security_auditlevel;
TRUNCATE TABLE mssql_security_configoptions;
TRUNCATE TABLE mssql_security_dbproperties;
TRUNCATE TABLE mssql_security_encryption;
TRUNCATE TABLE mssql_security_groups;
TRUNCATE TABLE mssql_security_guestconnect;
TRUNCATE TABLE mssql_security_logins;
TRUNCATE TABLE mssql_security_orphanedusers;
TRUNCATE TABLE mssql_sec_pubperm;
TRUNCATE TABLE mssql_security_registryinfo;
TRUNCATE TABLE mssql_security_sa;
TRUNCATE TABLE mssql_security_sqlserveraudit;
TRUNCATE TABLE mssql_collect_run;

-- ===========================================================================
-- SQLcl : configuration du format de chargement
-- ===========================================================================
SET LOADFORMAT CSV
SET LOADFORMAT COLUMN_NAMES OFF
SET LOADFORMAT DELIMITER ,
SET LOADFORMAT ENCLOSURES ""
SET LOAD SCAN_ROWS 0
SET LOAD ERRORS UNLIMITED
SET LOAD BATCHES_PER_COMMIT 0
SET LOAD COMMIT OFF

-- ===========================================================================
-- MSSQL – Inventaire
-- ===========================================================================

PROMPT -- LOADING: ../collect/mssql_hosts.csv
LOAD mssql_hosts ../collect/mssql_hosts.csv
PROMPT -- LOADING: ../collect/mssql_databases.csv
LOAD mssql_databases ../collect/mssql_databases.csv
PROMPT -- LOADING: ../collect/mssql_files.csv
LOAD mssql_files ../collect/mssql_files.csv
PROMPT -- LOADING: ../collect/mssql_logins.csv
LOAD mssql_logins ../collect/mssql_logins.csv
PROMPT -- LOADING: ../collect/mssql_users.csv
LOAD mssql_users ../collect/mssql_users.csv
PROMPT -- LOADING: ../collect/mssql_loginwoperm.csv
LOAD mssql_loginwoperm ../collect/mssql_loginwoperm.csv
PROMPT -- LOADING: ../collect/mssql_validatelogin.csv
LOAD mssql_validatelogin ../collect/mssql_validatelogin.csv
PROMPT -- LOADING: ../collect/mssql_backup.csv
LOAD mssql_backup ../collect/mssql_backup.csv

-- ===========================================================================
-- MSSQL – Sécurité
-- ===========================================================================

PROMPT -- LOADING: ../collect/mssql_security_auditlevel.csv
LOAD mssql_security_auditlevel ../collect/mssql_security_auditlevel.csv
PROMPT -- LOADING: ../collect/mssql_security_configoptions.csv
LOAD mssql_security_configoptions ../collect/mssql_security_configoptions.csv
PROMPT -- LOADING: ../collect/mssql_security_dbproperties.csv
LOAD mssql_security_dbproperties ../collect/mssql_security_dbproperties.csv
PROMPT -- LOADING: ../collect/mssql_security_encryption.csv
LOAD mssql_security_encryption ../collect/mssql_security_encryption.csv
PROMPT -- LOADING: ../collect/mssql_security_groups.csv
LOAD mssql_security_groups ../collect/mssql_security_groups.csv
PROMPT -- LOADING: ../collect/mssql_security_guestconnect.csv
LOAD mssql_security_guestconnect ../collect/mssql_security_guestconnect.csv
PROMPT -- LOADING: ../collect/mssql_security_logins.csv
LOAD mssql_security_logins ../collect/mssql_security_logins.csv
PROMPT -- LOADING: ../collect/mssql_security_orphanedusers.csv
LOAD mssql_security_orphanedusers ../collect/mssql_security_orphanedusers.csv
PROMPT -- LOADING: ../collect/mssql_sec_pubperm.csv
LOAD mssql_sec_pubperm ../collect/mssql_sec_pubperm.csv
PROMPT -- LOADING: ../collect/mssql_security_registryinfo.csv
LOAD mssql_security_registryinfo ../collect/mssql_security_registryinfo.csv
PROMPT -- LOADING: ../collect/mssql_security_sa.csv
LOAD mssql_security_sa ../collect/mssql_security_sa.csv
PROMPT -- LOADING: ../collect/mssql_security_sqlserveraudit.csv
LOAD mssql_security_sqlserveraudit ../collect/mssql_security_sqlserveraudit.csv

-- ===========================================================================
-- Journal des passages (#24) : métadonnées du passage, puis enregistrement.
-- Dans la même transaction que les LOAD : un échec annule les deux.
-- ===========================================================================
PROMPT -- LOADING: ../collect/mssql_collect_run.csv
LOAD mssql_collect_run ../collect/mssql_collect_run.csv

SET SERVEROUTPUT ON
DECLARE
   l_collect_id varchar2(32);
BEGIN
   l_collect_id := pkg_dbinv_collect_run.register_from_staging('MSSQL');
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
    send_error_mail "dbInventory MSSQL — erreur SQLcl (code ${SQLCL_EXIT})" \
        "$(grep -E 'ORA-[0-9]+|Error report' "${LOG_FILE}" | head -20)"
    exit 1
fi

parse_load_log "${LOG_FILE}" || {
    send_error_mail "dbInventory MSSQL — erreurs de chargement" \
        "$(grep -E '^-- LOADING:|WARNING:|#INFO Number of rows in error' "${LOG_FILE}" | grep -A1 'WARNING')"
    exit 1
}

# =============================================================================
# Archivage des fichiers .csv MSSQL (#24)
# =============================================================================
# Le passage chargé : celui que le journal vient d'enregistrer LOADED.
COLLECT_RUN_ID="$(tr -d '\r' < "${LOG_FILE}" | sed -n 's/^COLLECT_RUN_ID=//p' | tail -1)"
log "Passage chargé : ${COLLECT_RUN_ID:-aucun collect_id dans le staging}"

# Desactive (DBINVENTORY_ARCHIVE=0) par les chargements de test, qui relisent
# les CSV que le chargement de production a deja archives, et par le retour
# arriere, qui recharge une archive : le passage est enregistre quand meme.
if [[ "${DBINVENTORY_ARCHIVE:-1}" == "1" ]]; then
    archive_run mssql "${COLLECT_RUN_ID}" 'mssql*.csv'
    purge_archives mssql "${COLLECT_RUN_ID}"
fi
log "Chargement terminé."
