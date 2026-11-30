#!/bin/bash
# Test du banc avec un faux sqlcmd et un faux plugin (critères 1 à 3 de l'Analyse du #19).
# Aucune base n'est jointe. Lancer : setup/targets/mssql/test/run_bench_test.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BENCH="${HERE}/../bench_chl_monitoring.sh"
INV="${HERE}/../../../inventory"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

mkdir -p "${W}/bin"
cp "${HERE}/fake_sqlcmd" "${W}/bin/sqlcmd"
# Le vrai check_mssql.sh préfixe le PATH de /opt/mssql-tools18/bin : on retire cette ligne
# dans une copie pour que le faux sqlcmd passe toujours devant.
sed '/^export PATH=/d' "${INV}/dbMonitoring/bin/check_mssql.sh" > "${W}/check_mssql.sh"

export PATH="${W}/bin:${PATH}"
export BENCH_CHECK_MSSQL="${W}/check_mssql.sh"
export BENCH_PLUGIN="${HERE}/fake_check_mssql_health"
export BENCH_REF_USER=monitoring BENCH_REF_PASS='Ref#Secret 1' \
       BENCH_CAND_USER=chl_monitoring BENCH_CAND_PASS='Cand$Secret*2'
# Pas de /opt/mssql-tools18/bin réel devant le faux sqlcmd.
export BENCH_TOOLS_DIR="${W}/pas-de-tools"
export FAKE_DENY_USER=chl_monitoring

fail=0
check() { # libellé condition(0=ok)
    if [ "$2" -eq 0 ]; then echo "  OK    $1"; else echo "  ECHEC $1"; fail=1; fi
}
run() { # scénario : le reste de l'environnement est déjà posé
    BENCH_OUT_DIR="${W}/out_$1" "$BENCH" "fake-host,1433" > "${W}/$1.out" 2>&1
    echo $? > "${W}/$1.rc"
}

echo "Scénario 1 : mêmes réponses pour les deux comptes"
FAKE_DENY_MATCH="" run s1
check "code retour 0" "$([ "$(cat "${W}/s1.rc")" = 0 ]; echo $?)"
check "aucune ligne ÉCART" "$(grep -q 'ÉCART' "${W}/s1.out"; [ $? -ne 0 ]; echo $?)"
check "tous les checks lancés (5 + modes + SQL)" "$([ "$(grep -c '^ZBX ' "${W}/s1.out")" = 5 ] && [ "$(grep -c '^SQL ' "${W}/s1.out")" -ge 15 ] && [ "$(grep -c '^HEALTH ' "${W}/s1.out")" -ge 40 ]; echo $?)"

echo "Scénario 2 : mode du plugin refusé au candidat seulement"
FAKE_DENY_MODE=failed-jobs run s2
check "code retour 1" "$([ "$(cat "${W}/s2.rc")" = 1 ]; echo $?)"
check "ligne failed-jobs marquée ÉCART" "$(grep -E '^HEALTH +failed-jobs .*ÉCART' "${W}/s2.out" >/dev/null; echo $?)"
check "message d'erreur du candidat affiché" "$(grep -q 'permission denied on mode failed-jobs' "${W}/s2.out"; echo $?)"
unset FAKE_DENY_MODE

echo "Scénario 3 : refus sur un mode check_mssql.sh (sqlcmd sans -b ni -r1 : refus sur stdout, avalé)"
FAKE_DENY_MATCH="sys.databases" run s3
check "check_database_online : 0:OK des deux côtés, pas d'ÉCART (limite connue, voir la doc)" "$(grep -E '^ZBX +check_database_online +0:OK +0:OK *$' "${W}/s3.out" >/dev/null; echo $?)"
check "check_connect reste 0:OK des deux côtés" "$(grep -E '^ZBX +check_connect +0:OK +0:OK *$' "${W}/s3.out" >/dev/null; echo $?)"

echo "Scénario 4 : requête SQL refusée au candidat seulement"
FAKE_DENY_MATCH="mssql_getlogins.sql" run s4
check "code retour 1" "$([ "$(cat "${W}/s4.rc")" = 1 ]; echo $?)"
check "mssql_getlogins marquée ÉCART avec le message Msg 229" "$(grep -A1 -E '^SQL +mssql_getlogins .*ÉCART' "${W}/s4.out" | grep -q 'Msg 229'; echo $?)"

echo "Scénario 5 : même nombre de lignes, contenu différent"
FAKE_DENY_MATCH="" FAKE_DIFF_MATCH="mssql_getdbinfo" run s5
check "code retour 1" "$([ "$(cat "${W}/s5.rc")" = 1 ]; echo $?)"
check "mssql_getdbinfo marquée ÉCART" "$(grep -E '^SQL +mssql_getdbinfo .*ÉCART' "${W}/s5.out" >/dev/null; echo $?)"
check "écart de contenu signalé (CONTENU), pas de nombre de lignes" "$(grep -E '^SQL +mssql_getdbinfo .*lignes=3 +rc=0 lignes=3 CONTENU' "${W}/s5.out" >/dev/null; echo $?)"
check "les deux sorties sont gardées" "$([ -s "$(ls -d "${W}"/out_s5/*)/ref/mssql_getdbinfo.out" ] && [ -s "$(ls -d "${W}"/out_s5/*)/cand/mssql_getdbinfo.out" ]; echo $?)"

echo "Scénario 6 : aucun mot de passe dans les sorties ni les fichiers"
leak=0
for p in 'Ref#Secret 1' 'Cand$Secret*2'; do
    grep -rqF -- "$p" "${W}"/*.out "${W}"/out_s* && leak=1
done
check "aucune occurrence des deux mots de passe (écran, CSV, dossiers de résultats)" "$leak"
check "le message de refus est bien présent, mot de passe masqué" "$(grep -rq 'secret \*\*\*' "${W}"/out_s4; echo $?)"

echo "Scénario 7 : le plugin reçoit --statefilesdir (le faux rend UNKNOWN sans)"
check "aucun mode du plugin en UNKNOWN au scénario 1" "$(grep -E '^HEALTH .*3:UNKNOWN' "${W}/s1.out" >/dev/null; [ $? -ne 0 ]; echo $?)"

echo "Scénario 8 : usage"
BENCH_REF_PASS= "$BENCH" fake-host,1433 >/dev/null 2>&1; rc=$?
check "mot de passe manquant : code 2" "$([ $rc = 2 ]; echo $?)"

echo "Scénario 9 : BENCH_PLUGIN_OPTS ajouté à chaque appel du plugin"
FAKE_REQUIRE_OPT=--method FAKE_DENY_MATCH="" run s9a
check "sans BENCH_PLUGIN_OPTS, le faux (qui exige --method) répond UNKNOWN" "$(grep -qE '^HEALTH .*3:UNKNOWN' "${W}/s9a.out"; echo $?)"
BENCH_PLUGIN_OPTS="--method dbi" FAKE_REQUIRE_OPT=--method FAKE_DENY_MATCH="" run s9b
check "avec BENCH_PLUGIN_OPTS='--method dbi' : code 0, plus d'UNKNOWN" "$([ "$(cat "${W}/s9b.rc")" = 0 ] && ! grep -qE '^HEALTH .*3:UNKNOWN' "${W}/s9b.out"; echo $?)"

echo "Scénario 10 : sqlcmd introuvable, le message dit où le banc a cherché"
( PATH=/usr/bin:/bin BENCH_TOOLS_DIR="${W}/pas-de-tools" "$BENCH" fake-host,1433 > "${W}/s10.out" 2>&1; echo $? > "${W}/s10.rc" )
if command -v sqlcmd >/dev/null 2>&1 && PATH=/usr/bin:/bin command -v sqlcmd >/dev/null 2>&1; then
    echo "  (sqlcmd réel dans /usr/bin : scénario ignoré)"
else
    check "code 2 et message avec le dossier cherché" "$([ "$(cat "${W}/s10.rc")" = 2 ] && grep -q "pas-de-tools" "${W}/s10.out"; echo $?)"
fi

echo "Scénario 11 : aucune expansion de tableau sans la forme sûre pour bash 4.2"
check "chaque \${T[@]} du banc est de la forme \${T[@]+...}" "$(grep -qE '(^|[^+])"\$\{[A-Za-z_]+\[@\]\}"' "$BENCH"; [ $? -ne 0 ]; echo $?)"

if [ $fail -eq 0 ]; then echo "TEST OK"; else echo "TEST EN ÉCHEC"; fi
exit $fail
