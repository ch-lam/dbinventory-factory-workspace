#!/bin/bash
# =============================================================================
# get_info_oracle_common.sh — bibliothèque commune aux scripts de collecte Oracle
# À sourcer, ne pas exécuter directement.
# =============================================================================

# ── Environnement Oracle client ───────────────────────────────────────────────
# export ORACLE_HOME="${ORACLE_HOME:-/inventory/OracleClient/instantclient_23_9}"
# export TNS_ADMIN="${TNS_ADMIN:-${ORACLE_HOME}/network}"
# export LD_LIBRARY_PATH="${ORACLE_HOME}"
# export PATH="${PATH}:${ORACLE_HOME}"

MONITORING_USER="monitoring"
MAIL_TO="lambert.christophe@chl.lu"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Mot de passe du compte de collecte : MONITORING_ORACLE_PASS, lu dans le .env
# (voir _dbinventory_env.sh et ../.env.example). Jamais dans le dépôt.
source "${SCRIPT_DIR}/_dbinventory_env.sh"
dbinv_monitoring_pass oracle

LIST_DIR="${SCRIPT_DIR}/../collect"
LIST_FILE="${SCRIPT_DIR}/../collect/oracle_database_lists.lst"

# Identifiant du passage de collecte (#24) : COLL_ID_YYYYMMDD_HH24MISS. Il est
# fixé UNE fois par passage par get_info_oracle_all.sh (DBINV_COLLECT_ID, voir
# _collect_run.sh), si bien que l'inventaire et la sécurité d'un même passage le
# partagent. Lancé seul, le collecteur en génère un, et efface les métadonnées
# d'un passage précédent, qui ne décrivent plus les CSV. Sa date (substr 9, 8)
# date la donnée derrière un score (v_entity_collect_date). finalize_lst le
# préfixe à chaque ligne produite.
if [[ -n "${DBINV_COLLECT_ID:-}" ]]; then
    collect_id="${DBINV_COLLECT_ID}"
else
    collect_id="COLL_ID_$(date +%Y%m%d_%H%M%S)"
    rm -f "${LIST_DIR}/oracle_collect_run.csv"
fi

# ── Helpers ───────────────────────────────────────────────────────────────────
log()     { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
err()     { log "ERROR: $*" >&2; }
log_err() { err "$*"; printf '%s\n' "$*" >> "${LIST_DIR}/error_db.lst"; }


# Exécute le SQL fourni sur stdin contre une base cible.
#
# WHENEVER SQLERROR CONTINUE garde les autres requêtes de la session quand
# l'une d'elles échoue. Mais l'erreur, elle, se perdait : les appelants jettent
# la sortie, et finalize_lst retire du spool les lignes ORA-. Une requête cassée
# faisait ainsi disparaître des bases sans un mot -- les trois 23ai sont restées
# hors de oracle_databases de cette façon. Chaque erreur distincte va donc dans
# error_db.lst, que report_errors envoie par mail. La sortie est rendue telle
# quelle : les appelants qui la lisent ne voient aucune différence.
sql_run() {
    local dsn=$1
    local service="${dsn##*/}"
    local user="${MONITORING_USER}"
    if [[ "$service" == *23* || "$service" == *19* ]]; then
        user="C##${MONITORING_USER}"
    fi
    local out sql_err
    out=$( {
        printf 'WHENEVER SQLERROR CONTINUE\n'
        printf 'SET ECHO OFF\nSET FEEDBACK OFF\nSET HEADING OFF\nSET PAGESIZE 0\n'
        printf 'SET LINESIZE 32767\nSET TRIMSPOOL ON\n'
        printf "ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';\n"
        cat
        printf '\nEXIT;\n'
    } | sqlplus -s "${user}/${MONITORING_PASS}@${dsn}" )
    printf '%s\n' "${out}"
    while IFS= read -r sql_err; do
        log_err "${service} : ${sql_err}"
    done < <(printf '%s\n' "${out}" | grep -E '^(ORA|SP2)-[0-9]+' | sort -u || true)
}

# Vérifie la disponibilité et retourne le statut de la base.
status_check() {
    local dsn=$1
    local service="${dsn##*/}"
    local user="${MONITORING_USER}"
    if [[ "$service" == *23* || "$service" == *19* ]]; then
        user="C##${MONITORING_USER}"
    fi
    sqlplus -s "${user}/${MONITORING_PASS}@${dsn}" 2>/dev/null <<'EOF'
WHENEVER SQLERROR EXIT FAILURE
SET FEEDBACK OFF
SET HEADING OFF
SET PAGESIZE 0
SELECT database_role || ',' || cdb || ',' || REGEXP_SUBSTR((SELECT version FROM v$instance), '^\d+')
FROM   v$database;
EXIT;
EOF
}

# ── Mode de chiffrement réseau mesuré (client REJECTED) ──────────────────────
# Pourquoi : la table SYSTEM.HIST_SESSION_ENCRYPTION n'est pas posée partout, et
# aucune vue ne dit si le serveur IMPOSE le chiffrement (SQLNET.ENCRYPTION_SERVER
# = REQUIRED). Une seconde connexion avec un client en SQLNET.ENCRYPTION_CLIENT =
# REJECTED le dit sans licence ni objet posé sur la base : un serveur REQUIRED
# refuse la négociation (ORA-12660), tout autre serveur accepte.

# Crée le dossier TNS_ADMIN dédié, renseigne NET_PROBE_DIR (à supprimer par un
# trap chez l'appelant). Le sqlnet.ora habituel du serveur de collecte est repris
# ($TNS_ADMIN, puis $ORACLE_HOME/network/admin) ; seule la ligne
# SQLNET.ENCRYPTION_CLIENT change. À appeler hors sous-shell.
net_probe_dir_init() {
    NET_PROBE_DIR=$(mktemp -d)
    local src="" cand
    for cand in "${TNS_ADMIN:-}/sqlnet.ora" "${ORACLE_HOME:-}/network/admin/sqlnet.ora"; do
        if [[ "${cand}" != /sqlnet.ora && -f "${cand}" ]]; then src="${cand}"; break; fi
    done
    {
        [[ -n "${src}" ]] && { grep -Eiv '^[[:space:]]*SQLNET\.ENCRYPTION_CLIENT[[:space:]]*=' "${src}" || true; }
        printf 'SQLNET.ENCRYPTION_CLIENT = REJECTED\n'
    } > "${NET_PROBE_DIR}/sqlnet.ora"
}

# Mesure le mode d'une base. Rend REQUIRED, NOT_REQUIRED ou UNKNOWN sur stdout.
# Le mot de passe passe par l'entrée standard de sqlplus (CONNECT), jamais en
# argument. ORA-12660 n'est pas une erreur ; le reste donne UNKNOWN, consigné.
# Usage : net_mode_probe <dsn>   (après net_probe_dir_init)
net_mode_probe() {
    local dsn=$1
    local service="${dsn##*/}"
    local user="${MONITORING_USER}"
    if [[ "$service" == *23* || "$service" == *19* ]]; then
        user="C##${MONITORING_USER}"
    fi
    local out code
    out=$(TNS_ADMIN="${NET_PROBE_DIR}" sqlplus -s /nolog 2>&1 <<SQL || true
WHENEVER SQLERROR EXIT FAILURE
CONNECT ${user}/${MONITORING_PASS}@${dsn}
SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'NETMODE:OK' FROM dual;
EXIT;
SQL
)
    if printf '%s\n' "${out}" | grep -q '^NETMODE:OK'; then
        echo NOT_REQUIRED
    elif printf '%s\n' "${out}" | grep -q 'ORA-12660'; then
        echo REQUIRED
    else
        code=$(printf '%s\n' "${out}" | grep -Eo '(ORA|SP2|TNS)-[0-9]+' | head -1 || true)
        log_err "${service} : mode de chiffrement réseau non mesuré (${code:-sans réponse})"
        echo UNKNOWN
    fi
}

# Trie, déduplique, filtre les artefacts sqlplus, supprime les lignes vides,
# puis préfixe l'identifiant de collecte.
#
# Le préfixe, et non le suffixe : le chargement SQLcl est positionnel sans
# en-tête, et la plupart de ces tables se terminent par compliance_score et
# date_value, qui ne sont PAS fournies par le CSV (elles ont un default). Un
# champ ajouté en fin de ligne atterrirait donc dans date_value. En tête, il
# occupe la première colonne et tout le reste suit, exactement comme côté MSSQL.
#
# Les lignes vides sont déjà écartées plus haut, donc aucun préfixe orphelin.
#
# Usage : finalize_lst src.tmp dst.lst
finalize_lst() {
    local src="$1" dst="$2"
    [[ -f "${src}" ]] || return 0
    sort -u "${src}" \
        | grep -v '^\s*$' \
        | grep ',' \
        | grep -Ev '^(SP2-|ORA-|ERROR )' \
        | grep -Ev '^\s+' \
        | grep -Eiv '\b(SELECT|FROM|WHERE|UNION|GROUP|ORDER|HAVING|JOIN)\b|\|\|' \
        | sed 's/""//g' \
        | sed "s/^/\"${collect_id}\",/" \
        > "${dst}" || true
    rm -f "${src}"
}

# Initialise (vide) les fichiers temporaires listés.
# Usage : init_temps tag1 tag2 ...  → crée ${LIST_DIR}/tag1_temp.csv …
init_temps() {
    mkdir -p "${LIST_DIR}"
    local f
    for f in "$@"; do : > "${LIST_DIR}/${f}_temp.csv"; done
}

# Envoie un email d'erreur et quitte avec code 1 si error_db.lst existe.
report_errors() {
    local subject="${1:-Oracle inventory: erreurs de connexion}"
    if [[ -f "${LIST_DIR}/error_db.lst" ]]; then
        mailx -s "${subject}" "${MAIL_TO}" \
            < <(printf 'Erreurs de collecte :\n'; cat "${LIST_DIR}/error_db.lst")
        exit 1
    fi
}
