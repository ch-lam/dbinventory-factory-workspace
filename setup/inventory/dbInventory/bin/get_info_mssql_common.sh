#!/bin/bash
# =============================================================================
# get_info_mssql_common — bibliothèque commune aux scripts de collecte MSSQL
# À sourcer, ne pas exécuter directement.
# =============================================================================

MAIL_TO="lambert.christophe@chl.lu"   # à adapter : équipe en charge des serveurs Windows/MSSQL

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Compte de collecte : MONITORING_MSSQL_USER (défaut monitoring) et son mot de
# passe MONITORING_MSSQL_PASS, lus dans le .env (voir _dbinventory_env.sh et
# ../.env.example). Jamais dans le dépôt.
source "${SCRIPT_DIR}/_dbinventory_env.sh"
dbinv_monitoring_pass mssql
MONITORING_USER="${MONITORING_MSSQL_USER:-monitoring}"

LIST_DIR="${SCRIPT_DIR}/../collect"
LIST_FILE="${SCRIPT_DIR}/../collect/mssql_database_lists.lst"
SQL_DIR="${SCRIPT_DIR}/sql"

# Journal de la collecte : tout ce que sqlcmd écrit sur stderr, un fichier par
# exécution (comme les load_mssql_*.log). SQLCMD_LAST_ERR garde la première ligne
# du dernier message d'erreur, pour log_err : un fichier, parce que sqlcmd_run
# tourne dans un tuyau, donc dans un sous-shell qui ne peut rien rendre au parent.
LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "${LOG_DIR}"
SQLCMD_LOG="${LOG_DIR}/$(basename "$0" .sh)_$(date '+%Y%m%d_%H%M%S').log"
SQLCMD_LAST_ERR="$(mktemp)"
trap 'rm -f "${SQLCMD_LAST_ERR}"' EXIT

# Identifiant du passage de collecte (#24) : COLL_ID_YYYYMMDD_HH24MISS. Il est
# fixé UNE fois par passage par get_info_mssql_all.sh (DBINV_COLLECT_ID, voir
# _collect_run.sh), si bien que l'inventaire et la sécurité d'un même passage le
# partagent. Lancé seul, le collecteur en génère un, et efface les métadonnées
# d'un passage précédent, qui ne décrivent plus les CSV. Sa date (substr 9, 8)
# date la donnée derrière un score (v_entity_collect_date).
# Les collecteurs le préfixent à chaque ligne produite.
if [[ -n "${DBINV_COLLECT_ID:-}" ]]; then
    collect_id="${DBINV_COLLECT_ID}"
else
    collect_id="COLL_ID_$(date +%Y%m%d_%H%M%S)"
    rm -f "${LIST_DIR}/mssql_collect_run.csv"
fi
echo "Starting collect : $collect_id"

# ── Helpers ───────────────────────────────────────────────────────────────────
log()     { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
log_err() {
    # log_err "message"                   : anomalie sans sqlcmd (ligne de périmètre mal formée)
    # log_err "hote,port" script.sql      : échec de sqlcmd ; le message vient de sqlcmd_run
    local line="$1" msg
    if [[ $# -ge 2 ]]; then
        msg="$(cat "${SQLCMD_LAST_ERR}" 2>/dev/null)"
        line="$1 | $2 | ${msg:-échec sans message (voir ${SQLCMD_LOG})}"
    fi
    log "ERROR: ${line}" >&2
    printf '%s\n' "${line}" >> "${LIST_DIR}/error_db.lst"
}

# Lance sqlcmd. Le mot de passe passe par SQLCMDPASSWORD, posée pour cette seule
# commande : jamais en argument (visible dans ps), jamais exportée.
#   -b  une erreur SQL donne un code retour non nul
#   -r1 les messages d'erreur vont sur stderr, jamais dans les données (CSV)
# Le stderr est ajouté au journal de la collecte ; s'il y a échec, sa première
# ligne non vide est gardée pour log_err. Ne jamais mettre set -x ici : il
# afficherait le mot de passe.
# Usage : sqlcmd_run_raw label sqlcmd_args... ; code retour de sqlcmd (label : instance et script, pour le journal)
sqlcmd_run_raw() {
    local label="$1" rc=0 errf; shift
    errf="$(mktemp)"
    : > "${SQLCMD_LAST_ERR}"
    SQLCMDPASSWORD="${MONITORING_PASS}" sqlcmd -U "${MONITORING_USER}" -C -b -r1 "$@" 2> "${errf}" || rc=$?
    if [[ -s "${errf}" ]]; then
        { printf -- '--- %s rc=%s\n' "${label}" "${rc}"; cat "${errf}"; } >> "${SQLCMD_LOG}"
    fi
    if ((rc != 0)); then
        grep -m1 -v '^[[:space:]]*$' "${errf}" > "${SQLCMD_LAST_ERR}" || true
    fi
    rm -f "${errf}"
    return "${rc}"
}

# Exécute un fichier SQL contre une instance MSSQL cible.
# Usage : sqlcmd_run "host,port" sql_file
sqlcmd_run() {
    local target="$1" sql_file="$2"
    sqlcmd_run_raw "${target} $(basename "${sql_file}")" -S "${target}" \
           -i "${sql_file}" -h-1 -W -w 999 -s","
}

# Vérifie la disponibilité d'une instance : sqlcmd rend 0 ET la requête de
# contrôle a répondu (une ligne non vide, le nom du serveur).
# Retourne 0 si accessible, non-zero sinon (message dans SQLCMD_LAST_ERR).
status_check() {
    local target="$1" out
    out="$(sqlcmd_run_raw "${target} status_check" -S "${target}" \
               -Q "SET NOCOUNT ON; SELECT @@SERVERNAME;" -h-1 -W)" || return 1
    if ! grep -q '[^[:space:]]' <<< "${out}"; then
        echo "aucune réponse à la requête de contrôle" > "${SQLCMD_LAST_ERR}"
        return 1
    fi
}

# grep -v pour un tuyau : rend 0 même quand rien ne passe le filtre (grep rend 1
# sur une sortie vide, ce que set -o pipefail prendrait pour un échec de sqlcmd).
# Seule une vraie erreur de grep (code 2) échoue.
drop_lines() { grep -v "$@" || [[ $? -eq 1 ]]; }

# Trie, déduplique, filtre les artefacts sqlcmd, normalise les séparateurs de path.
# Usage : finalize_lst src_temp.csv dst.lst
finalize_lst() {
    local src="$1" dst="$2"
    [[ -f "${src}" ]] || return 0
    sort -u "${src}" \
        | grep -v '^\s*$' \
        | grep ',' \
        | grep -Ev '\([0-9]+ rows? affected\)' \
        | grep -iv 'Sqlcmd:' \
        | grep -iv 'Changed database' \
        | sed 's/\\/\//g' \
        | sed 's/""//g' \
        > "${dst}" || true
    rm -f "${src}"
}

# Initialise (vide) les fichiers temporaires.
# Usage : init_temps tag1 tag2 ...  → crée ${LIST_DIR}/tag1_temp.csv …
init_temps() {
    mkdir -p "${LIST_DIR}"
    local f
    for f in "$@"; do : > "${LIST_DIR}/${f}_temp.csv"; done
}

# Envoie un email d'erreur et quitte avec code 1 si error_db.lst existe.
report_errors() {
    local subject="${1:-MSSQL inventory: erreurs de connexion}"
    if [[ -f "${LIST_DIR}/error_db.lst" ]]; then
        mailx -s "${subject}" "${MAIL_TO}" \
            < <(printf 'Collecte impossible pour :\n'; cat "${LIST_DIR}/error_db.lst")
        exit 1
    fi
}
