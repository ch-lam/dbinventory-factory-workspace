#!/bin/bash
# =============================================================================
# _collect_archive.sh — archive et purge des CSV d'un passage (#24)
# À sourcer par load_info_<moteur>.sh, après avoir positionné SCRIPT_DIR.
#
# Une archive par passage chargé et par moteur :
#     collect/<moteur>/<collect_id>/     (ex. collect/mssql/COLL_ID_20261221_020000/)
# Elle contient les CSV du moteur tels qu'ils ont été chargés, dont
# <moteur>_collect_run.csv. C'est ce qu'un retour arrière réinjecte.
#
# Purge, à chaque chargement archivé : une archive de plus de 30 jours (date de
# modification du dossier) est supprimée, sauf celle du passage courant du
# moteur, celui que le chargement vient d'enregistrer LOADED au journal, quel
# que soit son âge : une collecte en panne depuis un mois ne perd pas sa seule
# archive. Les dossiers d'avant #24, collect/<yymmddHHMMSS>/ (un moteur chacun,
# tous moteurs mêlés), suivent la même règle des 30 jours.
#
# DBINVENTORY_ARCHIVE_DAYS change la durée (défaut 30).
# =============================================================================

ARCHIVE_ROOT="${SCRIPT_DIR}/../collect"
ARCHIVE_DAYS="${DBINVENTORY_ARCHIVE_DAYS:-30}"

# Copie les CSV du moteur dans collect/<moteur>/<collect_id>/.
# Usage : archive_run <moteur> <collect_id> <motif des CSV, ex. 'mssql*.csv'>
# Sans collect_id (staging sans identifiant), le dossier se nomme
# SANS_COLLECT_ID_<yymmddHHMMSS>.
archive_run() {
    local engine="$1" cid="$2" pattern="$3" dir
    [[ -n "${cid}" ]] || cid="SANS_COLLECT_ID_$(date '+%y%m%d%H%M%S')"
    dir="${ARCHIVE_ROOT}/${engine}/${cid}"
    mkdir -p "${dir}"
    # shellcheck disable=SC2086 # le motif doit s'étendre
    cp "${ARCHIVE_ROOT}"/${pattern} "${dir}/"
    log "Fichiers archivés dans collect/${engine}/${cid}/"
}

# Purge les archives de plus de ARCHIVE_DAYS jours, sauf celle du passage
# courant <keep>. Sans <keep>, les archives du moteur ne sont pas purgées : on
# ne sait pas laquelle protéger.
# Usage : purge_archives <moteur> <collect_id du passage courant>
purge_archives() {
    local engine="$1" keep="$2" d n=0
    if [[ -d "${ARCHIVE_ROOT}/${engine}" ]]; then
        if [[ -z "${keep}" ]]; then
            log "Purge des archives ${engine} sautée : passage courant inconnu."
        else
            while IFS= read -r d; do
                [[ "$(basename "${d}")" == "${keep}" ]] && continue
                rm -rf "${d}" && n=$((n + 1))
            done < <(find "${ARCHIVE_ROOT}/${engine}" -mindepth 1 -maxdepth 1 -type d -mmin +"$((ARCHIVE_DAYS * 1440))")
        fi
    fi
    # Anciens dossiers yymmddHHMMSS (avant #24) : douze chiffres, rien d'autre.
    while IFS= read -r d; do
        rm -rf "${d}" && n=$((n + 1))
    done < <(find "${ARCHIVE_ROOT}" -mindepth 1 -maxdepth 1 -type d \
                  -name '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]' \
                  -mmin +"$((ARCHIVE_DAYS * 1440))")
    log "Purge des archives de plus de ${ARCHIVE_DAYS} jours : ${n} dossier(s) supprimé(s)${keep:+, ${engine}/${keep} gardé}."
}
