#!/bin/bash
# =============================================================================
# rollback_collect.sh — retire le passage courant d'un moteur et remet
# dbInventory sur un passage valide archivé (#24)
#
# Usage :
#   rollback_collect.sh <oracle|mssql|postgres> [collect_id] --reason "<texte>"
#                       [--by <qui>] [--snapshot-date YYYY-MM-DD] [--yes] [--dry-run]
#
#   collect_id        passage à recharger (SUPERSEDED). Par défaut : le dernier
#                     passage valide avant le courant (previous_valid_run).
#   --reason          obligatoire : pourquoi le passage courant est retiré.
#   --by              qui retire (défaut : l'utilisateur OS).
#   --snapshot-date   date du recalcul des faits et des scores (défaut : le
#                     jour). En DEMO, la date du jeu (fixtures/world.json).
#   --yes             pas de question avant d'écrire.
#   --dry-run         affiche le plan et s'arrête : rien n'est écrit.
#
# Base visée : comme les loaders, DBINVENTORY_TARGET (prod par défaut, ou test)
# avec les secrets du .env, ou DBINVENTORY_CONN_NAME (_dbinventory_env.sh).
#
# L'ordre est celui de l'en-tête de R__pkg_dbinv_collect_run.sql :
#   1. cible = collect_id donné, ou previous_valid_run ; retiré = current_run ;
#   2. l'archive collect/<moteur>/<cible>/ existe et contient ce passage ;
#   3. ses CSV <moteur>_*.csv remplacent ceux du moteur dans collect/ (les
#      autres moteurs ne sont pas touchés), puis
#      DBINVENTORY_ARCHIVE=0 load_info_<moteur>.sh : la cible redevient LOADED,
#      le passage retiré SUPERSEDED ;
#   4. retire_run(moteur, passage retiré, raison, qui) + commit ;
#   5. compute_info_all.sh, à --snapshot-date (DBINVENTORY_SNAPSHOT_DATE).
#
# Codes de sortie :
#   0  fait (ou plan affiché, --dry-run)
#   2  appel incorrect (raison absente, moteur inconnu, date invalide...)
#   3  refus : l'état du journal ou des archives ne permet pas le retour
#      arrière. Rien n'a été changé (ni collect/, ni le staging, ni le journal)
#   4  abandon à la confirmation : rien n'a été changé
#   1  échec en cours de route : le message dit où on en est et quoi faire
#
# Outillage portable (AGENTS.md) : SQLcl lit son stdin dans un vrai fichier
# vide, son script lui est passé en chemin Windows sous Git Bash (cygpath -m),
# avec -Dorg.jline.terminal.provider=dumb. Aucun argument ne commence par « / » :
# MSYS_NO_PATHCONV n'est pas nécessaire.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COLLECT_DIR="${SCRIPT_DIR}/../collect"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { local rc="$1"; shift; printf 'ERREUR: %s\n' "$*" >&2; exit "${rc}"; }

usage() {
    sed -n '6,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ── Arguments ─────────────────────────────────────────────────────────────────
ENGINE="" TARGET_ID="" REASON="" BY="" SNAPSHOT_DATE="" ASSUME_YES=0 DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --reason)        [[ $# -ge 2 ]] || die 2 "--reason attend un texte."; REASON="$2"; shift 2 ;;
        --reason=*)      REASON="${1#*=}"; shift ;;
        --by)            [[ $# -ge 2 ]] || die 2 "--by attend un nom."; BY="$2"; shift 2 ;;
        --by=*)          BY="${1#*=}"; shift ;;
        --snapshot-date) [[ $# -ge 2 ]] || die 2 "--snapshot-date attend YYYY-MM-DD."; SNAPSHOT_DATE="$2"; shift 2 ;;
        --snapshot-date=*) SNAPSHOT_DATE="${1#*=}"; shift ;;
        --yes|-y)        ASSUME_YES=1; shift ;;
        --dry-run)       DRY_RUN=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        -*)              die 2 "option inconnue : $1 (voir --help)." ;;
        *)
            if   [[ -z "${ENGINE}" ]];    then ENGINE="$1"
            elif [[ -z "${TARGET_ID}" ]]; then TARGET_ID="$1"
            else die 2 "argument en trop : $1 (voir --help)."
            fi
            shift ;;
    esac
done

# Une raison d'une seule ligne : elle va telle quelle au journal.
REASON="$(printf '%s' "${REASON}" | tr '\r\n\t' '   ' | sed 's/^ *//; s/ *$//')"
[[ -n "${REASON}" ]] || die 2 "--reason \"<texte>\" est obligatoire : le journal garde pourquoi un passage est retiré."

ENGINE="$(printf '%s' "${ENGINE}" | tr '[:upper:]' '[:lower:]')"
case "${ENGINE}" in
    oracle|mssql|postgres) ;;
    "") die 2 "moteur manquant : oracle, mssql ou postgres." ;;
    *)  die 2 "moteur inconnu : '${ENGINE}' (oracle, mssql ou postgres attendu)." ;;
esac
ENGINE_UC="$(printf '%s' "${ENGINE}" | tr '[:lower:]' '[:upper:]')"

# Un collect_id ne contient que lettres, chiffres et « _ » : c'est aussi ce qui
# permet de l'écrire sans risque dans un littéral SQL.
if [[ -n "${TARGET_ID}" && ! "${TARGET_ID}" =~ ^[A-Za-z0-9_]+$ ]]; then
    die 2 "collect_id invalide : '${TARGET_ID}'."
fi

SNAPSHOT_DATE="${SNAPSHOT_DATE:-$(date '+%Y-%m-%d')}"
[[ "${SNAPSHOT_DATE}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] \
    || die 2 "--snapshot-date : YYYY-MM-DD attendu, reçu '${SNAPSHOT_DATE}'."

BY="${BY:-${USER:-${USERNAME:-$(id -un 2>/dev/null || echo inconnu)}}}"
BY="$(printf '%s' "${BY}" | tr '\r\n\t' '   ')"

# ── Base visée ────────────────────────────────────────────────────────────────
source "${SCRIPT_DIR}/_dbinventory_env.sh"
dbinv_sqlcl_args
if [[ -n "${DBINVENTORY_CONN_NAME:-}" ]]; then
    DB_LABEL="connexion SQLcl ${DBINVENTORY_CONN_NAME}"
else
    case "${DBINVENTORY_TARGET}" in
        prod) DB_LABEL="prod (${DBINVENTORY_USER}@${DBINVENTORY_PROD_DSN})" ;;
        test) DB_LABEL="test (${DBINVENTORY_USER}@${DBINVENTORY_TEST_DSN})" ;;
    esac
fi

LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/rollback_${ENGINE}_$(date '+%Y%m%d_%H%M%S').log"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

to_win() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# sql_script <fichier.sql> : lance le script, sortie sur stdout (et dans le
# log). Rend le code de SQLcl, ou 1 si la sortie porte une erreur Oracle :
# SQLcl peut rendre 0 malgré elle.
sql_script() {
    local script="$1" out="${WORK}/sql.out" rc=0
    : > "${WORK}/empty_stdin"
    JAVA_TOOL_OPTIONS="-Duser.language=en -Dorg.jline.terminal.provider=dumb" \
        sql "${SQLCL_ARGS[@]}" @"$(to_win "${script}")" < "${WORK}/empty_stdin" > "${out}" 2>&1 || rc=$?
    grep -v 'Picked up JAVA_TOOL_OPTIONS' "${out}" | tr -d '\r' | tee -a "${LOG_FILE}"
    if [[ "${rc}" -eq 0 ]] && grep -qE '(ORA|PLS|SP2)-[0-9]+|IOException' "${out}"; then rc=1; fi
    return "${rc}"
}

# Message clair pour les codes du package (en-tête de R__pkg_dbinv_collect_run.sql).
explain_ora() {
    local out="$1"
    case "${out}" in
        *ORA-20801*) echo "moteur inconnu du journal." ;;
        *ORA-20802*) echo "collect_id manquant." ;;
        *ORA-20803*) echo "le passage visé a été retiré (RETIRED) : il ne se recharge pas." ;;
        *ORA-20804*) echo "passage inconnu du journal." ;;
        *ORA-20805*) echo "le passage est déjà retiré." ;;
        *ORA-20806*) echo "raison obligatoire." ;;
        *ORA-20807*) echo "le passage à retirer est encore le passage courant (LOADED) : le rechargement de la cible n'a pas pris." ;;
        *ORA-20808*) echo "le passage à retirer est le seul passage valide du moteur." ;;
        *ORA-20809*) echo "après le rechargement, le passage courant n'est pas la cible." ;;
        *ORA-06550*|*PLS-00201*|*ORA-00942*) echo "pkg_dbinv_collect_run ou collect_run absent de la base visée (V__011 et le package sont requis)." ;;
        *) echo "voir ${LOG_FILE}." ;;
    esac
}

# ── 1. Lecture du journal (rien n'est écrit) ──────────────────────────────────
QUERY_SQL="${WORK}/query.sql"
cat > "${QUERY_SQL}" <<SQL
-- rollback_collect:query
whenever sqlerror exit failure
set feedback off
set heading off
set serveroutput on
declare
   l_status varchar2(32);
begin
   dbms_output.put_line('CURRENT=' || pkg_dbinv_collect_run.current_run('${ENGINE_UC}'));
   dbms_output.put_line('PREVIOUS=' || pkg_dbinv_collect_run.previous_valid_run('${ENGINE_UC}'));
   if '${TARGET_ID}' is not null then
      select max(status) into l_status
        from collect_run
       where engine = '${ENGINE_UC}' and collect_id = '${TARGET_ID}';
      dbms_output.put_line('TARGET_STATUS=' || nvl(l_status, 'UNKNOWN'));
   end if;
end;
/
exit
SQL

log "Lecture du journal des passages ${ENGINE_UC} (${DB_LABEL})..."
QUERY_OUT=""
if ! QUERY_OUT="$(sql_script "${QUERY_SQL}")"; then
    die 3 "lecture du journal impossible : $(explain_ora "${QUERY_OUT}") Rien n'a été changé."
fi
value_of() { printf '%s\n' "${QUERY_OUT}" | sed -n "s/^$1=//p" | tail -1 | sed 's/ *$//'; }
CURRENT="$(value_of CURRENT)"
PREVIOUS="$(value_of PREVIOUS)"
TARGET_STATUS="$(value_of TARGET_STATUS)"

[[ -n "${CURRENT}" ]] || die 3 "aucun passage ${ENGINE_UC} courant (LOADED) au journal : rien à retirer. Rien n'a été changé."

if [[ -n "${TARGET_ID}" ]]; then
    case "${TARGET_STATUS}" in
        SUPERSEDED) ;;
        UNKNOWN) die 3 "passage ${ENGINE_UC} ${TARGET_ID} inconnu du journal (ORA-20804). Rien n'a été changé." ;;
        RETIRED) die 3 "passage ${ENGINE_UC} ${TARGET_ID} retiré : il ne se recharge pas (ORA-20803). Rien n'a été changé." ;;
        LOADED)  die 3 "${TARGET_ID} est le passage courant : on ne le recharge pas à la place de lui-même. Rien n'a été changé." ;;
        *)       die 3 "statut inattendu pour ${TARGET_ID} : '${TARGET_STATUS}'. Rien n'a été changé." ;;
    esac
    TARGET="${TARGET_ID}"
else
    [[ -n "${PREVIOUS}" ]] || die 3 "aucun passage ${ENGINE_UC} valide antérieur à ${CURRENT} : rien sur quoi revenir. Rien n'a été changé."
    TARGET="${PREVIOUS}"
fi
[[ "${TARGET}" != "${CURRENT}" ]] || die 3 "la cible ${TARGET} est le passage courant. Rien n'a été changé."

# ── 2. Archive de la cible ────────────────────────────────────────────────────
ARCHIVE="${COLLECT_DIR}/${ENGINE}/${TARGET}"
ARCHIVE_SHOWN="collect/${ENGINE}/${TARGET}/"
[[ -d "${ARCHIVE}" ]] || die 3 "archive absente : ${ARCHIVE_SHOWN} (purgée après ${DBINVENTORY_ARCHIVE_DAYS:-30} jours, ou passage chargé avec DBINVENTORY_ARCHIVE=0). Rien n'a été changé."

shopt -s nullglob
ARCHIVE_FILES=( "${ARCHIVE}/${ENGINE}"_*.csv )
CURRENT_FILES=( "${COLLECT_DIR}/${ENGINE}"_*.csv )
shopt -u nullglob
[[ -f "${ARCHIVE}/${ENGINE}_hosts.csv" ]] \
    || die 3 "archive incomplète : ${ARCHIVE_SHOWN}${ENGINE}_hosts.csv manque. Rien n'a été changé."

# Le passage que le loader enregistrera, calculé comme
# pkg_dbinv_collect_run.register_from_staging : les métadonnées si elles
# décrivent les données, sinon le plus grand collect_id du staging d'inventaire.
first_fields() { tr -d '\r' < "$1" | sed -n 's/^"\{0,1\}\([^",]*\)"\{0,1\},.*/\1/p' | grep -v '^$' || true; }
ANCHOR="$(first_fields "${ARCHIVE}/${ENGINE}_hosts.csv" | LC_ALL=C sort | tail -1)"
META_ID="" META_ROWS=0
if [[ -f "${ARCHIVE}/${ENGINE}_collect_run.csv" ]]; then
    META_ROWS="$(tr -d '\r' < "${ARCHIVE}/${ENGINE}_collect_run.csv" | grep -c . || true)"
    META_ID="$(first_fields "${ARCHIVE}/${ENGINE}_collect_run.csv" | tail -1)"
fi
if [[ "${META_ROWS}" -eq 1 && -n "${META_ID}" && ( -z "${ANCHOR}" || "${ANCHOR}" == "${META_ID}" ) ]]; then
    ARCHIVED_ID="${META_ID}"
else
    ARCHIVED_ID="${ANCHOR}"
fi
[[ "${ARCHIVED_ID}" == "${TARGET}" ]] \
    || die 3 "l'archive ${ARCHIVE_SHOWN} contient le passage '${ARCHIVED_ID:-aucun collect_id}', pas ${TARGET}. Rien n'a été changé."

# ── 3. Plan ───────────────────────────────────────────────────────────────────
cat <<PLAN

Retour arrière d'une collecte
  Moteur            : ${ENGINE_UC} (les autres moteurs ne sont pas touchés)
  Passage retiré    : ${CURRENT}
  Passage rechargé  : ${TARGET}
  Archive           : ${ARCHIVE_SHOWN} (${#ARCHIVE_FILES[@]} fichier(s) ${ENGINE}_*.csv)
  Base visée        : ${DB_LABEL}
  Raison            : ${REASON}
  Par               : ${BY}
  Date du recalcul  : ${SNAPSHOT_DATE}

Étapes :
  1. remplacer les ${#CURRENT_FILES[@]} fichier(s) collect/${ENGINE}_*.csv par ceux de l'archive
     (ceux d'avant sont gardés de côté et remis en place si le chargement échoue) ;
  2. DBINVENTORY_ARCHIVE=0 load_info_${ENGINE}.sh : ${TARGET} redevient LOADED ;
  3. retire_run('${ENGINE_UC}', '${CURRENT}') : RETIRED, puis commit ;
  4. compute_info_all.sh au ${SNAPSHOT_DATE}.

PLAN

if [[ "${DRY_RUN}" -eq 1 ]]; then
    log "--dry-run : rien n'a été changé."
    exit 0
fi

if [[ "${ASSUME_YES}" -ne 1 ]]; then
    printf 'Confirmer le retour arrière ? [o/N] '
    ANSWER=""
    read -r ANSWER || true
    case "${ANSWER}" in
        o|O|oui|OUI|y|Y|yes|YES) ;;
        *) log "Abandon : rien n'a été changé."; exit 4 ;;
    esac
fi

# ── 4. Recopie de l'archive dans collect/ ─────────────────────────────────────
BACKUP="${WORK}/collect_before"
mkdir -p "${BACKUP}"
if [[ ${#CURRENT_FILES[@]} -gt 0 ]]; then
    cp -p "${CURRENT_FILES[@]}" "${BACKUP}/"
fi

restore_collect() {
    rm -f "${COLLECT_DIR}/${ENGINE}"_*.csv
    shopt -s nullglob
    local saved=( "${BACKUP}/${ENGINE}"_*.csv )
    shopt -u nullglob
    if [[ ${#saved[@]} -gt 0 ]]; then cp -p "${saved[@]}" "${COLLECT_DIR}/"; fi
}

log "Recopie de ${ARCHIVE_SHOWN} dans collect/ (${ENGINE}_*.csv seulement)..."
rm -f "${COLLECT_DIR}/${ENGINE}"_*.csv
cp -p "${ARCHIVE_FILES[@]}" "${COLLECT_DIR}/"

# ── 5. Chargement ─────────────────────────────────────────────────────────────
log "Chargement de ${TARGET} (load_info_${ENGINE}.sh, sans archive)..."
LOAD_RC=0
( cd "${SCRIPT_DIR}" && DBINVENTORY_ARCHIVE=0 "./load_info_${ENGINE}.sh" ) || LOAD_RC=$?
if [[ "${LOAD_RC}" -ne 0 ]]; then
    restore_collect
    cat >&2 <<MSG
ERREUR: le chargement de ${TARGET} a échoué (code ${LOAD_RC}) : aucun passage n'a été retiré.
  - collect/${ENGINE}_*.csv : les fichiers d'avant le retour arrière (${CURRENT}) sont remis en place ;
  - le journal n'a pas changé (le loader annule son enregistrement) ;
  - le staging ${ENGINE_UC} peut être vide ou partiel : le loader commence par TRUNCATE.
À faire : recharger le passage courant, puis chercher la cause dans bin/logs/load_${ENGINE}_*.log :
    cd ${SCRIPT_DIR} && DBINVENTORY_ARCHIVE=0 ./load_info_${ENGINE}.sh
Ne pas lancer compute_info_all.sh sur un staging partiel.
MSG
    exit 1
fi

# ── 6. Retrait du passage ─────────────────────────────────────────────────────
sql_quote() { printf '%s' "$1" | sed "s/'/''/g"; }
RETIRE_SQL="${WORK}/retire.sql"
cat > "${RETIRE_SQL}" <<SQL
-- rollback_collect:retire
whenever sqlerror exit failure rollback
set define off
set feedback off
set serveroutput on
begin
   if nvl(pkg_dbinv_collect_run.current_run('${ENGINE_UC}'), '-') <> '${TARGET}' then
      raise_application_error(-20809, 'Passage courant ${ENGINE_UC} : '
         || nvl(pkg_dbinv_collect_run.current_run('${ENGINE_UC}'), 'aucun') || ', ${TARGET} attendu.');
   end if;
   pkg_dbinv_collect_run.retire_run(
      p_engine     => '${ENGINE_UC}',
      p_collect_id => '${CURRENT}',
      p_reason     => '$(sql_quote "${REASON}")',
      p_retired_by => '$(sql_quote "${BY}")');
   commit;
   dbms_output.put_line('Passage ${ENGINE_UC} ${CURRENT} retiré.');
end;
/
exit
SQL

log "Retrait de ${CURRENT}..."
RETIRE_OUT=""
if ! RETIRE_OUT="$(sql_script "${RETIRE_SQL}")"; then
    cat >&2 <<MSG
ERREUR: ${TARGET} est rechargé (LOADED) mais ${CURRENT} n'a pas été retiré : $(explain_ora "${RETIRE_OUT}")
  - collect/ et le staging ${ENGINE_UC} portent ${TARGET} ; ${CURRENT} est SUPERSEDED.
  - Ne pas relancer rollback_collect.sh sans collect_id : il retirerait ${TARGET}.
À faire : retirer ${CURRENT} à la main, puis recalculer :
    exec pkg_dbinv_collect_run.retire_run('${ENGINE_UC}', '${CURRENT}', '<raison>', '<qui>'); commit;
    cd ${SCRIPT_DIR} && DBINVENTORY_SNAPSHOT_DATE=${SNAPSHOT_DATE} ./compute_info_all.sh
MSG
    exit 1
fi

# ── 7. Recalcul ───────────────────────────────────────────────────────────────
log "Recalcul des faits et des scores au ${SNAPSHOT_DATE} (compute_info_all.sh)..."
COMPUTE_RC=0
( cd "${SCRIPT_DIR}" && DBINVENTORY_SNAPSHOT_DATE="${SNAPSHOT_DATE}" ./compute_info_all.sh ) || COMPUTE_RC=$?
if [[ "${COMPUTE_RC}" -ne 0 ]]; then
    cat >&2 <<MSG
ERREUR: le recalcul a échoué (code ${COMPUTE_RC}) après le retrait.
  - Le journal est juste : ${CURRENT} RETIRED, ${TARGET} LOADED, et le staging porte ${TARGET}.
  - Les faits et les scores du ${SNAPSHOT_DATE} sont encore ceux d'avant : à recalculer.
À faire, la cause corrigée (bin/logs/compute_*.log) :
    cd ${SCRIPT_DIR} && DBINVENTORY_SNAPSHOT_DATE=${SNAPSHOT_DATE} ./compute_info_all.sh
MSG
    exit 1
fi

log "Retour arrière terminé : ${ENGINE_UC} ${CURRENT} retiré, ${TARGET} rechargé, scores du ${SNAPSHOT_DATE} recalculés."
log "Log : ${LOG_FILE}"
