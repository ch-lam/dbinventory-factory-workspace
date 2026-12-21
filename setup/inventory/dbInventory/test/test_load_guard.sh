#!/bin/bash
# =============================================================================
# test_load_guard.sh — un loader refuse un passage RETIRED AVANT le TRUNCATE
# (#24), sans base
#
# Les trois load_info_<moteur>.sh tournent sur une COPIE de bin/ dans un
# répertoire temporaire, avec un faux `sql` en tête du PATH :
#   - appelé sur un script (@fichier, marqueur « -- collect_guard:status ») :
#     c'est la lecture du journal ; il répond RUN_STATUS=FAKE_STATUS (et les
#     RETIRED_*), ou échoue sur demande (FAKE_GUARD_RC, FAKE_GUARD_OUT) ;
#   - appelé sur stdin : c'est la session TRUNCATE + LOAD ; il la garde dans
#     sessions/ et répond COLLECT_RUN_ID=…
#
# Contrôles : collect_id_of_csv (même choix que register_from_staging) ;
# passage RETIRED → code 3, message (quand, qui, pourquoi), aucune session donc
# aucun TRUNCATE, collect/ intact ; journal illisible → code 1, aucune
# session ; passage SUPERSEDED, inconnu ou sans collect_id → session lancée.
# Mail (faux mailx de test/fake/, qui range sujet et corps dans ${T}/mail) :
# un refus (RETIRED ou journal illisible) envoie le mail d'erreur du loader,
# sujet explicite et message du garde-fou dans le corps ; un passage chargé
# n'en envoie aucun ; sans mailx, le refus garde son code et n'écrit rien.
#
# Usage : bash test/test_load_guard.sh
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

GOOD=COLL_ID_20260901_020000
BAD=COLL_ID_20260901_140000

# Sans mailx : un faux qui répond comme un shell sans la commande.
mkdir -p "${T}/nomail"
printf '#!/bin/bash\necho "mailx: command not found" >&2\nexit 127\n' > "${T}/nomail/mailx"
chmod +x "${T}/nomail/mailx"

# ── Faux sql ──────────────────────────────────────────────────────────────────
mkdir -p "${T}/fakebin"
cat > "${T}/fakebin/sql" <<'FAKE'
#!/bin/bash
script=""
for a in "$@"; do [[ "${a}" == @* ]] && script="${a#@}"; done
if [[ -n "${script}" ]]; then
    cp "${script}" "${FAKE_DIR}/guard.sql"
    echo "guard" >> "${FAKE_DIR}/sql_calls"
    if [[ -n "${FAKE_GUARD_OUT:-}" || "${FAKE_GUARD_RC:-0}" -ne 0 ]]; then
        echo "${FAKE_GUARD_OUT:-}"; exit "${FAKE_GUARD_RC:-0}"
    fi
    echo "RUN_STATUS=${FAKE_STATUS:-UNKNOWN}"
    if [[ "${FAKE_STATUS:-}" == RETIRED ]]; then
        echo "RETIRED_AT=2026-09-01 15:00:00"
        echo "RETIRED_BY=tester"
        echo "RETIRED_REASON=${FAKE_REASON:-cible injoignable}"
    fi
    exit 0
fi
n="$(ls "${FAKE_DIR}/sessions" 2>/dev/null | wc -l)"
cat > "${FAKE_DIR}/sessions/session_${n}.sql"
echo "session" >> "${FAKE_DIR}/sql_calls"
echo "COLLECT_RUN_ID=${FAKE_LOADED:-}"
exit 0
FAKE
chmod +x "${T}/fakebin/sql"
export PATH="${T}/fakebin:${HERE}/fake:${PATH}" FAKE_DIR="${T}" FAKE_MAIL_OUT="${T}/mail"
export DBINVENTORY_CONN_NAME=FAKE_CONN DBINVENTORY_ENV_FILE="${T}/absent.env" DBINVENTORY_ARCHIVE=0

# prepare <moteur> <collect_id des données> : arbre neuf
prepare() {
    local engine="$1" cid="$2"
    rm -rf "${T}/bin" "${T}/collect" "${T}/sessions" "${T}/sql_calls" "${T}/guard.sql" "${T}/mail"
    mkdir -p "${T}/bin" "${T}/collect" "${T}/sessions"
    cp "${BIN_SRC}/load_info_${engine}.sh" "${BIN_SRC}/_dbinventory_env.sh" \
       "${BIN_SRC}/_collect_archive.sh" "${BIN_SRC}/_collect_guard.sh" "${T}/bin/"
    if [[ -n "${cid}" ]]; then
        printf '"%s","h1"\n"%s","h2"\n' "${cid}" "${cid}"          > "${T}/collect/${engine}_hosts.csv"
        printf '"%s","%s","2026-09-01 14:00:00"\n' "${cid}" "${engine}" > "${T}/collect/${engine}_collect_run.csv"
    else
        : > "${T}/collect/${engine}_hosts.csv"
    fi
    snapshot_collect > "${T}/before"
}
snapshot_collect() { ( cd "${T}/collect" && find . -type f | LC_ALL=C sort | xargs md5sum ); }
unchanged() { snapshot_collect | diff -q - "${T}/before" > /dev/null && echo oui || echo non; }
calls() { if [[ -f "${T}/sql_calls" ]]; then grep -c -- "$1" "${T}/sql_calls"; else echo 0; fi; }
mails() { if [[ -f "${T}/mail" ]]; then grep -c '^SUBJECT: ' "${T}/mail"; else echo 0; fi; }
subject() { sed -n 's/^SUBJECT: //p' "${T}/mail" 2>/dev/null | tail -1; }
truncates() { cat "${T}/sessions/"*.sql 2>/dev/null | grep -c 'TRUNCATE TABLE' || true; }

run() { # run <moteur>
    OUT="$(cd "${T}/bin" && "./load_info_$1.sh" < /dev/null 2>&1)"; RC=$?
}

echo "== collect_id_of_csv : le passage que register_from_staging enregistrera"
SCRIPT_DIR="${T}/bin"
# shellcheck source=../bin/_collect_guard.sh
source "${BIN_SRC}/_collect_guard.sh"
D="${T}/cid"; mkdir -p "${D}"
printf '"%s","h1"\n"%s","h2"\n' "${GOOD}" "${GOOD}" > "${D}/mssql_hosts.csv"
printf '"%s","MSSQL"\n' "${GOOD}" > "${D}/mssql_collect_run.csv"
check "métadonnées concordantes" "${GOOD}" "$(collect_id_of_csv "${D}" mssql)"
printf '"%s","MSSQL"\n' "${BAD}" > "${D}/mssql_collect_run.csv"
check "métadonnées d'un autre passage : collect_id des données" "${GOOD}" "$(collect_id_of_csv "${D}" mssql)"
printf '"%s","MSSQL"\n"%s","MSSQL"\n' "${GOOD}" "${GOOD}" > "${D}/mssql_collect_run.csv"
check "deux lignes de métadonnées : collect_id des données" "${GOOD}" "$(collect_id_of_csv "${D}" mssql)"
rm -f "${D}/mssql_collect_run.csv"
printf '"%s","h1"\n%s,h2\r\n' "${GOOD}" "${BAD}" > "${D}/mssql_hosts.csv"
check "sans métadonnées : le plus grand collect_id (guillemets, CRLF)" "${BAD}" "$(collect_id_of_csv "${D}" mssql)"
: > "${D}/mssql_hosts.csv"
printf '"%s","MSSQL"\n' "${GOOD}" > "${D}/mssql_collect_run.csv"
check "staging vide, métadonnées seules" "${GOOD}" "$(collect_id_of_csv "${D}" mssql)"
rm -f "${D}"/*
check "aucun fichier : vide" "" "$(collect_id_of_csv "${D}" mssql)"

for engine in mssql oracle postgres; do
    E="$(printf '%s' "${engine}" | tr '[:lower:]' '[:upper:]')"
    case "${engine}" in mssql) L=MSSQL ;; oracle) L=Oracle ;; postgres) L=PostgreSQL ;; esac

    echo "== ${engine} : passage RETIRED refusé avant toute écriture"
    prepare "${engine}" "${BAD}"
    FAKE_STATUS=RETIRED run "${engine}"
    check "${engine} RETIRED : code 3" 3 "${RC}"
    has   "${engine} RETIRED : message" \
          "le passage ${BAD} du moteur ${E} a été retiré le 2026-09-01 15:00:00 par tester : cible injoignable ; il ne se recharge pas" "${OUT}"
    has   "${engine} RETIRED : rien n'est écrit" "Rien n'a été chargé" "${OUT}"
    check "${engine} RETIRED : journal lu, aucune session TRUNCATE + LOAD" "1 0 0" \
          "$(calls guard) $(calls session) $(truncates)"
    check "${engine} RETIRED : collect/ intact (pas même le fichier de métadonnées)" oui "$(unchanged)"
    check "${engine} RETIRED : un mail d'erreur" 1 "$(mails)"
    check "${engine} RETIRED : sujet du mail" "dbInventory ${L} — passage retiré, chargement refusé" "$(subject)"
    M="$(cat "${T}/mail" 2>/dev/null)"
    has   "${engine} RETIRED : corps = message du garde-fou (passage, quand, qui, pourquoi)" \
          "le passage ${BAD} du moteur ${E} a été retiré le 2026-09-01 15:00:00 par tester : cible injoignable" "${M}"
    has   "${engine} RETIRED : le mail cite le log" "Log complet : ${T}/bin/logs/load_${engine}_" "${M}"
    LOGF="$(sed -n 's/^Log complet : //p' "${T}/mail" | tail -1)"
    has   "${engine} RETIRED : le log cité existe et porte le refus" "il ne se recharge pas" "$(cat "${LOGF}" 2>/dev/null)"
    G="$(cat "${T}/guard.sql" 2>/dev/null)"
    has   "${engine} lecture : whenever sqlerror" "whenever sqlerror exit failure" "${G}"
    has   "${engine} lecture : run_status du passage des CSV" \
          "pkg_dbinv_collect_run.run_status('${E}', '${BAD}')" "${G}"
    check "${engine} lecture : aucune écriture dans le script" 0 \
          "$(grep -ciE 'truncate|insert|update|delete|merge|commit|register_' "${T}/guard.sql")"

    echo "== ${engine} : passage connu ou nouveau, chargé comme avant"
    for st in SUPERSEDED LOADED UNKNOWN; do
        prepare "${engine}" "${GOOD}"
        FAKE_STATUS="${st}" FAKE_LOADED="${GOOD}" run "${engine}"
        check "${engine} ${st} : code 0" 0 "${RC}"
        check "${engine} ${st} : journal lu puis une session" "1 1" "$(calls guard) $(calls session)"
        check "${engine} ${st} : aucun mail" 0 "$(mails)"
    done
    has   "${engine} : la session commence bien par les TRUNCATE" "TRUNCATE TABLE ${engine}_hosts;" \
          "$(cat "${T}/sessions/"*.sql)"
    has   "${engine} : second rempart gardé (register_from_staging)" \
          "pkg_dbinv_collect_run.register_from_staging('${E}')" "$(cat "${T}/sessions/"*.sql)"

    echo "== ${engine} : journal illisible, rien n'est écrit"
    prepare "${engine}" "${GOOD}"
    FAKE_GUARD_RC=1 FAKE_GUARD_OUT="PLS-00302: component 'RUN_STATUS' must be declared" run "${engine}"
    check "${engine} erreur SQL : code 1" 1 "${RC}"
    has   "${engine} erreur SQL : message" "lecture du journal impossible" "${OUT}"
    check "${engine} erreur SQL : aucune session, collect/ intact" "0 oui" "$(calls session) $(unchanged)"
    check "${engine} erreur SQL : un mail, sujet explicite" \
          "1 dbInventory ${L} — journal des passages illisible, chargement refusé" "$(mails) $(subject)"
    has   "${engine} erreur SQL : l'erreur SQLcl dans le corps" "PLS-00302" "$(cat "${T}/mail" 2>/dev/null)"
    prepare "${engine}" "${GOOD}"
    FAKE_GUARD_OUT="java.io.IOException: Fonction incorrecte" run "${engine}"
    check "${engine} IOException rendue 0 : code 1, aucune session" "1 0" "${RC} $(calls session)"
    check "${engine} IOException rendue 0 : un mail" 1 "$(mails)"

    echo "== ${engine} : sans mailx, le refus garde son code et n'écrit rien"
    prepare "${engine}" "${BAD}"
    PATH="${T}/nomail:${PATH}" FAKE_STATUS=RETIRED run "${engine}"
    check "${engine} sans mailx : code 3, aucune session, collect/ intact" "3 0 oui" \
          "${RC} $(calls session) $(unchanged)"
    has   "${engine} sans mailx : l'échec de mailx est visible" "mailx: command not found" "${OUT}"
    prepare "${engine}" "${GOOD}"
    PATH="${T}/nomail:${PATH}" FAKE_GUARD_RC=1 FAKE_GUARD_OUT="ORA-00942" run "${engine}"
    check "${engine} sans mailx, journal illisible : code 1, aucune session" "1 0" "${RC} $(calls session)"
done

echo "== Raison qui cite un ORA- : toujours un refus, pas une erreur de lecture"
prepare mssql "${BAD}"
FAKE_STATUS=RETIRED FAKE_REASON="ORA-01555 pendant la collecte" run mssql
check "code 3" 3 "${RC}"
has   "raison affichée" "par tester : ORA-01555 pendant la collecte ; il ne se recharge pas" "${OUT}"

echo "== Aucun collect_id dans les CSV : pas de lecture, chargement comme avant"
prepare mssql ""
run mssql
check "code 0, journal non lu, une session, aucun mail" "0 0 1 0" "${RC} $(calls guard) $(calls session) $(mails)"

echo
if ((fails)); then echo "ÉCHEC : ${fails} contrôle(s) en échec"; exit 1; fi
echo "OK : tous les contrôles passent"
