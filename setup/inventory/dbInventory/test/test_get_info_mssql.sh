#!/bin/bash
# =============================================================================
# test_get_info_mssql.sh — prouve, sans SQL Server, que la collecte MSSQL rend
# visibles les erreurs de sqlcmd et choisit son compte par le .env (ticket #16).
#
# Un faux sqlcmd (test/fake/) et un faux mailx sont placés en tête du PATH. La
# collecte tourne sur une COPIE de bin/ dans un répertoire temporaire, avec son
# propre .env et ses propres listes : rien du dépôt ni d'un .env réel n'est lu.
#
#   test/test_get_info_mssql.sh             lance les contrôles (sortie 0 si tout passe)
#   test/test_get_info_mssql.sh --capture   réécrit test/expected/ (CSV de référence) ;
#                                           à faire avec le code d'AVANT un changement
#                                           de format, jamais pour « faire passer » le test
#   BIN_SRC=<dossier bin>                   collecte avec un autre bin/ (défaut : ../bin)
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_SRC="${BIN_SRC:-${HERE}/../bin}"
EXPECTED="${HERE}/expected"
CAPTURE=0; [[ "${1:-}" == "--capture" ]] && CAPTURE=1
PW='S3cret-Pw!42'

T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
fails=0
ok()   { printf '  ok   %s\n' "$*"; }
ko()   { printf '  FAIL %s\n' "$*"; fails=$((fails + 1)); }
check() { local d="$1"; shift; if "$@"; then ok "${d}"; else ko "${d}"; fi; }

# prepare <extra .env lines> : arbre neuf T/ (bin, collect, .env)
prepare() {
    rm -rf "${T}/bin" "${T}/collect" "${T}/.env" "${T}/trace" "${T}/mail"
    cp -r "${BIN_SRC}" "${T}/bin"; rm -rf "${T}/bin/logs"
    mkdir -p "${T}/collect"
    cat > "${T}/collect/mssql_database_lists.lst" <<LST
#ENVIRONMENT;LICENCE_TYPE;SQLSERVER_NAME:PORT
PRD;PROVIDER;alpha.test:1433
DEV;FREE;bravo.test:1434
TST;FREE;charlie.test
LST
    { printf "MONITORING_MSSQL_PASS='%s'\n" "${PW}"; printf '%s\n' "$@"; } > "${T}/.env"
}

# collect : lance les deux collecteurs ; rc_infra et rc_sec = leurs codes retour
collect() {
    export DBINVENTORY_ENV_FILE="${T}/.env"
    export FAKE_SQLCMD_TRACE="${T}/trace" FAKE_MAIL_OUT="${T}/mail"
    export PATH="${FAKE_DIR:-${HERE}/fake}:${HERE}/fake:${PATH}"
    : > "${T}/trace"; : > "${T}/mail"
    # chaque collecteur efface error_db.lst au départ : on en garde une copie par passage
    ( cd "${T}/bin" && ./get_info_mssql.sh          > "${T}/out_infra" 2>&1 ); rc_infra=$?
    cp "${T}/collect/error_db.lst" "${T}/err_infra" 2>/dev/null || : > "${T}/err_infra"
    ( cd "${T}/bin" && ./get_info_mssql_security.sh > "${T}/out_sec"   2>&1 ); rc_sec=$?
    cp "${T}/collect/error_db.lst" "${T}/err_sec" 2>/dev/null || : > "${T}/err_sec"
}

csvs() { ls "${T}/collect"/*.csv 2>/dev/null; }
same_as_expected() {
    local f n=0
    for f in $(csvs); do
        [[ -f "${EXPECTED}/$(basename "${f}")" ]] || { echo "    pas de référence pour $(basename "${f}")"; return 1; }
        cmp -s "${f}" "${EXPECTED}/$(basename "${f}")" || { echo "    différent : $(basename "${f}")"; return 1; }
        n=$((n + 1))
    done
    [[ ${n} -eq 20 ]] || { echo "    ${n} CSV au lieu de 20"; return 1; }
}

echo "== Scénario 1 : réponse normale"
prepare
collect
if ((CAPTURE)); then
    rm -rf "${EXPECTED}"; mkdir -p "${EXPECTED}"; cp $(csvs) "${EXPECTED}/"
    echo "  référence capturée : $(ls "${EXPECTED}" | wc -l) CSV dans ${EXPECTED}"; exit 0
fi
check "critère 1 : sorties 0 et aucune erreur signalée" \
    test "${rc_infra}${rc_sec}" = 00 -a ! -s "${T}/err_infra" -a ! -s "${T}/err_sec"
check "critère 1 : 20 CSV identiques octet pour octet à la référence" same_as_expected
check "#17 : mssql_validatelogin.csv est produit, vide, et sqlcmd n'a jamais lancé mssql_validatelogin.sql" \
    bash -c "test -f ${T}/collect/mssql_validatelogin.csv -a ! -s ${T}/collect/mssql_validatelogin.csv && ! grep -q mssql_validatelogin ${T}/trace"
check "#17 : plus de xp_instance_regread ni de sp_validatelogins dans les scripts appelés" \
    bash -c "! grep -rniE 'xp_instance_regread|sp_validatelogins' ${T}/bin/get_info_mssql*.sh \$(cd ${T}/bin; grep -ho 'mssql_[a-z]*\.sql' get_info_mssql*.sh | sort -u | sed 's|^|${T}/bin/sql/|' | grep -v mssql_validatelogin.sql)"

echo "== Scénario 2 : une erreur SQL sur un seul script (permission refusée)"
prepare
export FAKE_SQLCMD_FAIL_SCRIPT=mssql_getuserinfo.sql
collect
unset FAKE_SQLCMD_FAIL_SCRIPT
err="${T}/err_infra"
check "critère 2 : sortie 1 du collecteur touché, 0 de l'autre" test "${rc_infra}${rc_sec}" = 10
check "critère 2 : error_db.lst nomme l'instance, le script et le message" \
    bash -c "grep -q 'alpha.test,1433' '${err}' && grep -q 'mssql_getuserinfo.sql' '${err}' && grep -q 'Msg 297' '${err}'"
check "critère 2 : une ligne par instance (3), pas d'autre script signalé" \
    test "$(grep -c . "${err}")" = 3 -a "$(grep -vc mssql_getuserinfo.sql "${err}")" = 0
check "critère 2 : le mail liste l'erreur" grep -q 'Msg 297' "${T}/mail"
check "critère 2 : le message n'est dans aucun CSV" bash -c "! grep -l 'Msg 297\|permission' ${T}/collect/*.csv"
check "critère 2 : les autres CSV sont ceux de la référence" \
    bash -c "for f in ${T}/collect/*.csv; do b=\$(basename \$f); [[ \$b == mssql_users.csv ]] && continue; cmp -s \$f '${EXPECTED}'/\$b || exit 1; done"
check "critère 2 : mssql_users.csv ne contient aucune ligne de données" test ! -s "${T}/collect/mssql_users.csv"
check "critère 3b : le journal de collecte garde le stderr" \
    bash -c "grep -q 'Msg 297' ${T}/bin/logs/*.log"

echo "== Scénario 3 : instance injoignable (bravo)"
prepare
export FAKE_SQLCMD_DOWN="bravo.test,1434"
collect
unset FAKE_SQLCMD_DOWN
check "critère 3 : sorties 1 et 1" test "${rc_infra}${rc_sec}" = 11
check "critère 3 : bravo signalée" grep -q 'bravo.test,1434' "${err}"
check "critère 3 : une seule instance signalée" test "$(grep -c 'alpha\|charlie' "${err}")" = 0
check "critère 3 : les autres instances sont collectées" \
    bash -c "grep -q alpha ${T}/collect/mssql_hosts.csv && grep -q charlie ${T}/collect/mssql_hosts.csv && ! grep -q bravo ${T}/collect/mssql_hosts.csv"
check "critère 3 : l'erreur de connexion n'est dans aucun CSV" bash -c "! grep -il 'login timeout\|Sqlcmd' ${T}/collect/*.csv"

echo "== Scénario 4 : mot de passe"
prepare
collect
check "critère 4 : aucun -P dans les appels à sqlcmd de bin/" \
    bash -c "! grep -n 'sqlcmd.* -P\b' '${BIN_SRC}'/get_info_mssql*.sh '${BIN_SRC}'/tst_sqlcmd.sh"
check "critère 4 : le faux n'a jamais reçu -P, et toujours SQLCMDPASSWORD" \
    bash -c "test -s ${T}/trace && ! grep -q 'user_arg_P=yes' ${T}/trace && ! grep -qv 'env_pw=yes' ${T}/trace"
check "critère 3b : -b et -r1 sur chaque appel" \
    bash -c "! grep -qv 'b=1 r1=1' ${T}/trace"
check "critère 4 : le mot de passe n'est ni dans les journaux, ni dans error_db.lst, ni dans les CSV, ni dans la sortie" \
    bash -c "! grep -rlF -- '${PW}' ${T}/bin/logs ${T}/collect ${T}/out_infra ${T}/out_sec ${T}/mail 2>/dev/null"
check "critère 4 : SQLCMDPASSWORD n'est pas exporté au shell du collecteur" \
    bash -c "! grep -q 'export SQLCMDPASSWORD' '${BIN_SRC}'/get_info_mssql_common.sh"

echo "== Scénario 5 : compte de collecte"
prepare
collect
check "critère 5 : sans MONITORING_MSSQL_USER, compte monitoring" \
    bash -c "grep -q '^user=monitoring ' ${T}/trace && ! grep -qv '^user=monitoring ' ${T}/trace"
prepare "MONITORING_MSSQL_USER='chl_monitoring'"
collect
check "critère 5 : avec MONITORING_MSSQL_USER=chl_monitoring, compte chl_monitoring" \
    bash -c "grep -q '^user=chl_monitoring ' ${T}/trace && ! grep -qv '^user=chl_monitoring ' ${T}/trace"

echo "== Scénario 6 : une sortie vide n'est pas une erreur"
prepare
# un faux qui ne rend aucune ligne, sauf à la requête de contrôle
mkdir -p "${T}/fake_empty"
cat > "${T}/fake_empty/sqlcmd" <<'FAKE'
#!/bin/bash
for a in "$@"; do [[ "$a" == "-Q" ]] && { echo FAKESRV; exit 0; }; done
exit 0
FAKE
chmod +x "${T}/fake_empty/sqlcmd"
FAKE_DIR="${T}/fake_empty" collect
check "aucun script rendant 0 ligne (grep -v sans sortie compris) n'est signalé" \
    test "${rc_infra}${rc_sec}" = 00 -a ! -s "${T}/err_infra" -a ! -s "${T}/err_sec"

echo "== Scénario 7 : instance qui répond vide au contrôle"
prepare
cat > "${T}/fake_empty/sqlcmd" <<'FAKE'
#!/bin/bash
exit 0
FAKE
FAKE_DIR="${T}/fake_empty" collect
check "status_check : une réponse vide est une instance en erreur" \
    test "${rc_infra}${rc_sec}" = 11 -a "$(grep -c . "${T}/err_infra")" = 3

echo "== Scénario 8 : un passage, un collect_id (#24)"
# Une horloge qui avance d'une seconde à chaque lecture du collect_id : deux
# collecteurs qui le génèreraient chacun auraient deux identifiants.
prepare
mkdir -p "${T}/fake_clock"; echo 0 > "${T}/clock"
cat > "${T}/fake_clock/date" <<FAKE
#!/bin/bash
if [[ "\$*" == "+%Y%m%d_%H%M%S" ]]; then
    n=\$(( \$(cat "${T}/clock") + 1 )); echo \$n > "${T}/clock"
    printf '20261130_0930%02d\n' "\$n"; exit 0
fi
exec "${HERE}/fake/date" "\$@"
FAKE
chmod +x "${T}/fake_clock/date"
export DBINVENTORY_ENV_FILE="${T}/.env" FAKE_SQLCMD_TRACE="${T}/trace" FAKE_MAIL_OUT="${T}/mail"
export FAKE_SQLCMD_DOWN="bravo.test,1434"
( cd "${T}/bin" && PATH="${T}/fake_clock:${HERE}/fake:${PATH}" ./get_info_mssql_all.sh > "${T}/out_all" 2>&1 ); rc_all=$?
unset FAKE_SQLCMD_DOWN
meta="${T}/collect/mssql_collect_run.csv"
check "#24 : sortie 1 (bravo injoignable), métadonnées écrites" test "${rc_all}" = 1 -a -s "${meta}"
check "#24 : un seul collect_id dans tous les CSV du passage, celui des métadonnées" \
    bash -c "test \"\$(cut -d, -f1 ${T}/collect/*.csv | sort -u)\" = '\"COLL_ID_20261130_093001\"'"
check "#24 : métadonnées = moteur, début (heure du collect_id), fin, 3 cibles, 1 en échec" \
    test "$(cat "${meta}")" = '"COLL_ID_20261130_093001","MSSQL","2026-11-30 09:30:01","2026-11-30 09:45:00","3","1"'
check "#24 : la cible en échec vient des deux collecteurs (journal du passage)" \
    test "$(grep -c 'bravo.test,1434' "${T}/collect/mssql_run_errors.lst")" = 2
# Lancés seuls, chaque collecteur a son identifiant, et les métadonnées d'un
# passage précédent disparaissent : elles ne décrivent plus les CSV.
( cd "${T}/bin" && PATH="${T}/fake_clock:${HERE}/fake:${PATH}" ./get_info_mssql.sh > /dev/null 2>&1 )
( cd "${T}/bin" && PATH="${T}/fake_clock:${HERE}/fake:${PATH}" ./get_info_mssql_security.sh > /dev/null 2>&1 )
id_inv="$(cut -d, -f1 "${T}/collect/mssql_hosts.csv" | sort -u)"
id_sec="$(cut -d, -f1 "${T}/collect/mssql_security_sa.csv" | sort -u)"
check "#24 : lancé seul, un collecteur génère son propre collect_id et efface les métadonnées" \
    bash -c "test ! -f ${meta} && [[ '${id_inv}' == '\"COLL_ID_20261130_0930'??'\"' && '${id_sec}' == '\"COLL_ID_20261130_0930'??'\"' ]] \
             && [[ '${id_inv}' != '${id_sec}' && '${id_inv}' != '\"COLL_ID_20261130_093001\"' ]]"

echo
if ((fails)); then echo "ÉCHEC : ${fails} contrôle(s) en échec"; exit 1; fi
echo "OK : tous les contrôles passent"
