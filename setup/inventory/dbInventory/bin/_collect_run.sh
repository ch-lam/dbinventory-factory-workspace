#!/bin/bash
# =============================================================================
# _collect_run.sh — un passage de collecte d'un moteur (#24)
# À sourcer par get_info_<moteur>_all.sh, après avoir positionné SCRIPT_DIR.
#
# Un passage = une exécution de get_info_<moteur>_all.sh. Il a UN collect_id,
# COLL_ID_YYYYMMDD_HH24MISS, fixé ici au départ et exporté dans DBINV_COLLECT_ID :
# l'inventaire, la sécurité et les autres collecteurs du passage le reprennent
# (get_info_<moteur>_common.sh ne le génère que lancé seul). Deux passages le
# même jour ont donc deux identifiants, et l'archive du passage porte ce nom.
#
# À la fin du passage, collect/<moteur>_collect_run.csv donne ses métadonnées,
# au format du staging (positionnel, sans en-tête, collect_id en tête) :
#   "collect_id","MOTEUR","début","fin","cibles","cibles en échec"
# load_info_<moteur>.sh le charge dans <moteur>_collect_run et enregistre le
# passage au journal (collect_run, par pkg_dbinv_collect_run).
#
# Les cibles en échec : chaque collecteur efface error_db.lst à son départ, donc
# le fichier ne garde que les erreurs du dernier. collect_run_errors en ajoute
# le contenu, après chaque collecteur, à collect/<moteur>_run_errors.lst ; une
# cible compte une fois, quel que soit le nombre de ses erreurs.
#
# Usage :
#   collect_run_begin oracle|mssql|postgres
#   "${SCRIPT_DIR}/get_info_<moteur>.sh"; collect_run_errors   (après chaque collecteur)
#   collect_run_end
# =============================================================================

CR_LIST_DIR="${SCRIPT_DIR}/../collect"

# Commence le passage : collect_id, heure de début, journal d'erreurs vide.
collect_run_begin() {
    CR_ENGINE="$1"
    local stamp
    # Une seule lecture de l'horloge : le collect_id et le début du passage
    # disent la même seconde.
    stamp="$(date '+%Y%m%d_%H%M%S')"
    export DBINV_COLLECT_ID="COLL_ID_${stamp}"
    CR_STARTED_AT="$(cr_stamp_to_date "${stamp}")"
    mkdir -p "${CR_LIST_DIR}"
    CR_ERRORS="${CR_LIST_DIR}/${CR_ENGINE}_run_errors.lst"
    : > "${CR_ERRORS}"
    # Les métadonnées d'un passage précédent ne décrivent pas celui-ci.
    rm -f "${CR_LIST_DIR}/${CR_ENGINE}_collect_run.csv"
    printf '[%s] Passage %s : %s\n' "$(date '+%H:%M:%S')" "${CR_ENGINE}" "${DBINV_COLLECT_ID}"
}

# YYYYMMDD_HHMMSS -> YYYY-MM-DD HH:MM:SS (le format des dates des loaders).
cr_stamp_to_date() {
    local s="$1"
    printf '%s-%s-%s %s:%s:%s' "${s:0:4}" "${s:4:2}" "${s:6:2}" "${s:9:2}" "${s:11:2}" "${s:13:2}"
}

# Garde les erreurs du collecteur qui vient de tourner.
collect_run_errors() {
    if [[ -f "${CR_LIST_DIR}/error_db.lst" ]]; then
        cat "${CR_LIST_DIR}/error_db.lst" >> "${CR_ERRORS}"
    fi
}

# Vrai si une ligne du journal d'erreurs vaut exactement $1, ou commence par $2.
cr_err_matches() {
    awk -v eq="$1" -v pre="$2" '$0 == eq || (pre != "" && index($0, pre) == 1) { f = 1; exit } END { exit !f }' "${CR_ERRORS}"
}

# Rend 0 si la cible (ligne du .lst) est en échec dans ce passage. Chaque
# moteur nomme ses cibles à sa façon dans error_db.lst :
#   oracle   : la chaîne EZCONNECT entière, ou « <service> : <message> »
#   mssql    : « hôte,port », ou « hôte,port | script | message »
#   postgres : « hôte:port », ou « hôte:port/<base> »
# Une ligne de périmètre mal formée (sans 3e champ) est une cible en échec :
# le collecteur l'a signalée et ne l'a pas collectée.
cr_target_failed() {
    local server="$1" host port
    [[ -z "${server}" ]] && return 0
    case "${CR_ENGINE}" in
        oracle)
            cr_err_matches "${server}" "${server##*/} : " ;;
        mssql)
            host="${server%%:*}"
            if [[ "${server}" == *:* ]]; then port="${server##*:}"; else port=1433; fi
            cr_err_matches "${host},${port}" "${host},${port} | " ;;
        postgres)
            cr_err_matches "${server}" "${server}/" ;;
        *)
            return 1 ;;
    esac
}

# Termine le passage : écrit collect/<moteur>_collect_run.csv.
collect_run_end() {
    local lst="${CR_LIST_DIR}/${CR_ENGINE}_database_lists.lst"
    local ended_at targets=0 failed=0 env lic server
    ended_at="$(date '+%Y-%m-%d %H:%M:%S')"
    if [[ -f "${lst}" ]]; then
        # Même lecture du périmètre que les collecteurs (commentaires et lignes
        # vides écartés, doublons fusionnés).
        while IFS=';' read -r env lic server; do
            targets=$((targets + 1))
            if cr_target_failed "${server:-}"; then failed=$((failed + 1)); fi
        done < <(grep -v '^\s*#' "${lst}" | grep -v '^\s*$' | tr -d '\r' | sort -u)
    fi
    printf '"%s","%s","%s","%s","%s","%s"\n' \
        "${DBINV_COLLECT_ID}" "$(printf '%s' "${CR_ENGINE}" | tr '[:lower:]' '[:upper:]')" \
        "${CR_STARTED_AT}" "${ended_at}" "${targets}" "${failed}" \
        > "${CR_LIST_DIR}/${CR_ENGINE}_collect_run.csv"
    printf '[%s] Passage %s : %s cible(s), %s en échec -> %s\n' "$(date '+%H:%M:%S')" \
        "${DBINV_COLLECT_ID}" "${targets}" "${failed}" "${CR_ENGINE}_collect_run.csv"
}
