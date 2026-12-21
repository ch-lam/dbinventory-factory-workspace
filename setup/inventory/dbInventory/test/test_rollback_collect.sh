#!/bin/bash
# =============================================================================
# test_rollback_collect.sh — retour arrière d'une collecte (#24), sans base
#
# rollback_collect.sh tourne sur une COPIE de bin/ dans un répertoire
# temporaire, avec :
#   - un faux `sql` en tête du PATH : il répond à la lecture du journal selon
#     FAKE_CURRENT / FAKE_PREVIOUS / FAKE_TARGET_STATUS, garde le script de
#     retrait, et échoue sur demande (FAKE_RETIRE_RC) ;
#   - de faux load_info_mssql.sh et compute_info_all.sh qui notent leur appel
#     et échouent sur demande (FAKE_LOAD_RC, FAKE_COMPUTE_RC).
#
# Contrôles : refus (sans raison, moteur inconnu, pas de passage courant ou
# antérieur, collect_id inconnu, RETIRED ou courant, archive absente ou qui ne
# contient pas la cible) sans rien changer ; plan de --dry-run ; abandon à la
# confirmation ; retour arrière complet ; chargement en échec (collect/ remis
# en place, rien de retiré) ; recalcul en échec après le retrait.
#
# Usage : bash test/test_rollback_collect.sh
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_SRC="${HERE}/../bin"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

fails=0
check() { # <libellé> <attendu> <obtenu>
    if [[ "$2" == "$3" ]]; then echo "  ok   $1"; else echo "  FAIL $1 : attendu '$2', obtenu '$3'"; fails=$((fails + 1)); fi
}
has() { # <libellé> <motif> <texte>
    if grep -qF -- "$2" <<< "$3"; then echo "  ok   $1"; else echo "  FAIL $1 : « $2 » absent de :"; sed 's/^/         /' <<< "$3"; fails=$((fails + 1)); fi
}

BAD=COLL_ID_20260901_140000
GOOD=COLL_ID_20260901_020000

# ── Faux sql ──────────────────────────────────────────────────────────────────
mkdir -p "${T}/fakebin"
cat > "${T}/fakebin/sql" <<'FAKE'
#!/bin/bash
script=""
for a in "$@"; do [[ "${a}" == @* ]] && script="${a#@}"; done
kind="$(sed -n 's/^-- rollback_collect:\(.*\)$/\1/p' "${script}" | head -1)"
echo "${kind:-autre} $*" >> "${FAKE_DIR}/sql_calls"
case "${kind}" in
    query)
        echo "CURRENT=${FAKE_CURRENT:-}"
        echo "PREVIOUS=${FAKE_PREVIOUS:-}"
        grep -q TARGET_STATUS "${script}" && echo "TARGET_STATUS=${FAKE_TARGET_STATUS:-UNKNOWN}"
        exit 0 ;;
    retire)
        cp "${script}" "${FAKE_DIR}/retire.sql"
        if [[ "${FAKE_RETIRE_RC:-0}" -ne 0 ]]; then
            echo "ORA-20807: Le passage MSSQL est le passage courant"; exit "${FAKE_RETIRE_RC}"
        fi
        exit 0 ;;
esac
exit 9
FAKE
chmod +x "${T}/fakebin/sql"
export PATH="${T}/fakebin:${PATH}" FAKE_DIR="${T}"
export DBINVENTORY_CONN_NAME=FAKE_CONN DBINVENTORY_ENV_FILE="${T}/absent.env"

# prepare : arbre neuf (bin copié, faux loader et calcul, collect/ et archives)
prepare() {
    rm -rf "${T}/bin" "${T}/collect" "${T}/sql_calls" "${T}/retire.sql" "${T}/load_calls" "${T}/compute_calls"
    mkdir -p "${T}/bin" "${T}/collect/mssql/${GOOD}" "${T}/collect/mssql/${BAD}"
    cp "${BIN_SRC}/rollback_collect.sh" "${BIN_SRC}/_dbinventory_env.sh" "${BIN_SRC}/_collect_guard.sh" "${T}/bin/"
    cat > "${T}/bin/load_info_mssql.sh" <<'FAKE'
#!/bin/bash
{ echo "ARCHIVE=${DBINVENTORY_ARCHIVE:-}"; cat ../collect/mssql_hosts.csv; } >> "${FAKE_DIR}/load_calls"
exit "${FAKE_LOAD_RC:-0}"
FAKE
    cat > "${T}/bin/compute_info_all.sh" <<'FAKE'
#!/bin/bash
echo "SNAPSHOT=${DBINVENTORY_SNAPSHOT_DATE:-}" >> "${FAKE_DIR}/compute_calls"
exit "${FAKE_COMPUTE_RC:-0}"
FAKE
    chmod +x "${T}/bin/"*.sh
    local c="${T}/collect"
    # collect/ : le passage courant (mauvais), un fichier qu'il est seul à avoir,
    # et un autre moteur.
    printf '"%s","sqlsrv-prd-01.ghm.lan"\n' "${BAD}"                         > "${c}/mssql_hosts.csv"
    printf '"%s","MSSQL","2026-09-01 14:00:00"\n' "${BAD}"                   > "${c}/mssql_collect_run.csv"
    printf 'seulement dans le mauvais passage\n'                             > "${c}/mssql_extra.csv"
    printf '"COLL_ID_20260901_020000","ora1"\n'                              > "${c}/oracle_hosts.csv"
    printf 'PRD;F;a:1433\n'                                                  > "${c}/mssql_database_lists.lst"
    # Archive du bon passage.
    printf '"%s","sqlsrv-prd-01.ghm.lan"\n"%s","sqlsrv-tst-01.ghm.lan"\n' "${GOOD}" "${GOOD}" > "${c}/mssql/${GOOD}/mssql_hosts.csv"
    printf '"%s","MSSQL","2026-09-01 02:00:00"\n' "${GOOD}"                  > "${c}/mssql/${GOOD}/mssql_collect_run.csv"
    printf 'x\n'                                                             > "${c}/mssql/${GOOD}/mssql_backup.csv"
    cp "${c}"/mssql_*.csv "${c}/mssql/${BAD}/"
    snapshot_collect > "${T}/before"
}
snapshot_collect() { ( cd "${T}/collect" && find . -type f | LC_ALL=C sort | xargs md5sum ); }
unchanged() { snapshot_collect | diff -q - "${T}/before" > /dev/null && echo oui || echo non; }
calls() { if [[ -f "${T}/$1" ]]; then grep -c -- "${2:-.}" "${T}/$1"; else echo 0; fi; }

# run <args...> : lance la copie, rend « rc » puis la sortie dans OUT
run() {
    OUT="$(cd "${T}/bin" && ./rollback_collect.sh "$@" < /dev/null 2>&1)"; RC=$?
}

export FAKE_CURRENT="${BAD}" FAKE_PREVIOUS="${GOOD}" FAKE_TARGET_STATUS=""

echo "== Refus avant toute lecture de la base"
prepare
run mssql --yes
check "sans --reason : code 2" 2 "${RC}"
has   "sans --reason : message" "--reason" "${OUT}"
check "sans --reason : SQLcl pas appelé" 0 "$(calls sql_calls)"
check "sans --reason : collect/ intact" oui "$(unchanged)"
run mssql --reason "   " --yes
check "raison blanche : code 2" 2 "${RC}"
run db2 --reason "x" --yes
check "moteur inconnu : code 2" 2 "${RC}"
has   "moteur inconnu : message" "moteur inconnu" "${OUT}"
run mssql --reason x --snapshot-date 01/09/2026
check "date invalide : code 2" 2 "${RC}"
run mssql "COLL'ID" --reason x
check "collect_id invalide : code 2" 2 "${RC}"
check "aucun refus n'a appelé SQLcl" 0 "$(calls sql_calls)"

echo "== Refus selon le journal et les archives (rien de changé)"
prepare
FAKE_CURRENT="" run mssql --reason x --yes
check "pas de passage courant : code 3" 3 "${RC}"
has   "pas de passage courant : message" "aucun passage MSSQL courant" "${OUT}"
FAKE_PREVIOUS="" run mssql --reason x --yes
check "pas de passage antérieur : code 3" 3 "${RC}"
has   "pas de passage antérieur : message" "aucun passage MSSQL valide antérieur" "${OUT}"
FAKE_TARGET_STATUS=UNKNOWN run mssql COLL_ID_20250101_000000 --reason x --yes
check "collect_id inconnu : code 3" 3 "${RC}"
has   "collect_id inconnu : message" "inconnu du journal" "${OUT}"
FAKE_TARGET_STATUS=RETIRED run mssql "${GOOD}" --reason x --yes
check "collect_id RETIRED : code 3" 3 "${RC}"
has   "collect_id RETIRED : message" "il ne se recharge pas" "${OUT}"
FAKE_TARGET_STATUS=LOADED run mssql "${BAD}" --reason x --yes
check "collect_id courant : code 3" 3 "${RC}"
rm -rf "${T}/collect/mssql/${GOOD}"; snapshot_collect > "${T}/before"
run mssql --reason "collecte partielle" --yes
check "archive absente : code 3" 3 "${RC}"
has   "archive absente : message" "archive absente : collect/mssql/${GOOD}/" "${OUT}"
check "archive absente : collect/ intact" oui "$(unchanged)"
prepare
printf '"COLL_ID_20260830_020000","h"\n' > "${T}/collect/mssql/${GOOD}/mssql_hosts.csv"
printf '"COLL_ID_20260830_020000","MSSQL"\n' > "${T}/collect/mssql/${GOOD}/mssql_collect_run.csv"
snapshot_collect > "${T}/before"
run mssql --reason x --yes
check "archive d'un autre passage : code 3" 3 "${RC}"
has   "archive d'un autre passage : message" "contient le passage 'COLL_ID_20260830_020000'" "${OUT}"
check "refus : aucun chargement" 0 "$(calls load_calls)"
check "refus : aucun retrait" 0 "$(calls sql_calls retire)"
check "refus : collect/ intact" oui "$(unchanged)"

echo "== --dry-run : le plan, rien d'autre"
prepare
run mssql --reason "collecte partielle" --snapshot-date 2026-09-01 --by tester --dry-run
check "dry-run : code 0" 0 "${RC}"
has   "plan : moteur"           "Moteur            : MSSQL" "${OUT}"
has   "plan : passage retiré"   "Passage retiré    : ${BAD}" "${OUT}"
has   "plan : passage rechargé" "Passage rechargé  : ${GOOD}" "${OUT}"
has   "plan : archive"          "Archive           : collect/mssql/${GOOD}/ (3 fichier(s)" "${OUT}"
has   "plan : base visée"       "Base visée        : connexion SQLcl FAKE_CONN" "${OUT}"
has   "plan : raison"           "Raison            : collecte partielle" "${OUT}"
has   "plan : date du recalcul" "Date du recalcul  : 2026-09-01" "${OUT}"
check "dry-run : SQLcl appelé une fois, en lecture" "1 0" "$(calls sql_calls query) $(calls sql_calls retire)"
check "dry-run : ni chargement ni calcul" "0 0" "$(calls load_calls) $(calls compute_calls)"
check "dry-run : collect/ intact" oui "$(unchanged)"
FAKE_TARGET_STATUS=SUPERSEDED run mssql "${GOOD}" --reason x --dry-run
has   "collect_id SUPERSEDED donné (statut lu au journal) : accepté" "Passage rechargé  : ${GOOD}" "${OUT}"

echo "== Confirmation refusée"
prepare
OUT="$(cd "${T}/bin" && echo n | ./rollback_collect.sh mssql --reason x 2>&1)"; RC=$?
check "réponse « n » : code 4" 4 "${RC}"
check "réponse « n » : rien de chargé, collect/ intact" "0 oui" "$(calls load_calls) $(unchanged)"

echo "== Retour arrière complet"
prepare
run mssql --reason "cible tst injoignable, l'opérateur l'a dit" --by tester --snapshot-date 2026-09-01 --yes
check "code 0" 0 "${RC}"
check "collect/ : les CSV mssql de l'archive" "mssql_backup.csv mssql_collect_run.csv mssql_hosts.csv" \
    "$(cd "${T}/collect" && ls mssql_*.csv | tr '\n' ' ' | sed 's/ $//')"
check "collect/ : mssql_hosts.csv = celui de l'archive" oui \
    "$(cmp -s "${T}/collect/mssql_hosts.csv" "${T}/collect/mssql/${GOOD}/mssql_hosts.csv" && echo oui || echo non)"
check "collect/ : autre moteur et .lst intacts" "oui oui" \
    "$(grep -q ora1 "${T}/collect/oracle_hosts.csv" && echo oui) $([[ -f "${T}/collect/mssql_database_lists.lst" ]] && echo oui)"
check "loader appelé une fois, DBINVENTORY_ARCHIVE=0, sur l'archive" "1 1" \
    "$(calls load_calls ARCHIVE=0) $(calls load_calls sqlsrv-tst-01)"
R="$(cat "${T}/retire.sql" 2>/dev/null)"
has   "retrait : whenever sqlerror" "whenever sqlerror exit failure" "${R}"
has   "retrait : passage retiré"    "p_collect_id => '${BAD}'" "${R}"
has   "retrait : raison, apostrophe doublée" "p_reason     => 'cible tst injoignable, l''opérateur l''a dit'" "${R}"
has   "retrait : qui"               "p_retired_by => 'tester'" "${R}"
has   "retrait : vérifie que la cible est courante" "<> '${GOOD}'" "${R}"
check "calcul à la date demandée" "SNAPSHOT=2026-09-01" "$(cat "${T}/compute_calls" 2>/dev/null)"

echo "== Chargement en échec : collect/ remis en place, rien de retiré"
prepare
FAKE_LOAD_RC=1 run mssql --reason x --yes
check "code 1" 1 "${RC}"
check "collect/ identique à avant" oui "$(unchanged)"
check "aucun retrait, aucun calcul" "0 0" "$(calls sql_calls retire) $(calls compute_calls)"
has   "message : quoi faire" "DBINVENTORY_ARCHIVE=0 ./load_info_mssql.sh" "${OUT}"

echo "== Retrait en échec après le chargement"
prepare
FAKE_RETIRE_RC=1 run mssql --reason x --yes
check "code 1" 1 "${RC}"
has   "message : code du package expliqué" "encore le passage courant" "${OUT}"
has   "message : ne pas relancer sans collect_id" "Ne pas relancer rollback_collect.sh sans collect_id" "${OUT}"
check "aucun calcul" 0 "$(calls compute_calls)"

echo "== Recalcul en échec après le retrait"
prepare
FAKE_COMPUTE_RC=1 run mssql --reason x --snapshot-date 2026-09-01 --yes
check "code 1" 1 "${RC}"
check "retrait fait" 1 "$(calls sql_calls retire)"
has   "message : journal juste, scores à recalculer" "Le journal est juste" "${OUT}"
has   "message : commande du recalcul" "DBINVENTORY_SNAPSHOT_DATE=2026-09-01 ./compute_info_all.sh" "${OUT}"

echo
if ((fails)); then echo "ÉCHEC : ${fails} contrôle(s) en échec"; exit 1; fi
echo "OK : tous les contrôles passent"
