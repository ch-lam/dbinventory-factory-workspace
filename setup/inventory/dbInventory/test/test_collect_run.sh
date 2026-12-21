#!/bin/bash
# =============================================================================
# test_collect_run.sh — passage de collecte et archives (#24), sans base
#
#   1. _collect_run.sh : collect_id du passage, métadonnées, et cibles en échec
#      lues dans le journal d'erreurs, avec la façon dont chaque moteur nomme
#      ses cibles dans error_db.lst ;
#   2. _collect_archive.sh : archive collect/<moteur>/<collect_id>/ et purge à
#      30 jours (archive courante gardée, anciens dossiers yymmddHHMMSS purgés,
#      autres moteurs et autres dossiers intacts).
#
# Tout se passe dans un répertoire temporaire.
# Usage : bash test/test_collect_run.sh
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/collect"

fails=0
check() { # <libellé> <attendu> <obtenu>
    if [[ "$2" == "$3" ]]; then echo "  ok   $1"; else echo "  FAIL $1 : attendu '$2', obtenu '$3'"; fails=$((fails + 1)); fi
}
log() { :; }

SCRIPT_DIR="${T}/bin"
# shellcheck source=../bin/_collect_run.sh
source "${HERE}/../bin/_collect_run.sh"
# shellcheck source=../bin/_collect_archive.sh
source "${HERE}/../bin/_collect_archive.sh"

# passage <moteur> <contenu .lst> <contenu du journal d'erreurs> : rend la ligne de métadonnées
passage() {
    printf '%s\n' "$2" > "${T}/collect/$1_database_lists.lst"
    collect_run_begin "$1" > /dev/null
    printf '%s' "$3" > "${T}/collect/error_db.lst"
    collect_run_errors
    rm -f "${T}/collect/error_db.lst"
    collect_run_end > /dev/null
    cat "${T}/collect/$1_collect_run.csv"
}
field() { cut -d, -f"$1" <<< "$2" | tr -d '"'; }

echo "== Passage et métadonnées"
line="$(passage oracle $'#ENV;LIC;EZ\nPRD;SAP;h1:1521/ORCL\nPRD;SAP;h1:1521/ORCL\n\nDEV;SAP;h2:1521/ORCL2' '')"
cid="$(field 1 "${line}")"
check "collect_id en première colonne, au format COLL_ID_YYYYMMDD_HH24MISS" 1 \
    "$([[ "${cid}" =~ ^COLL_ID_[0-9]{8}_[0-9]{6}$ ]] && echo 1)"
check "collect_id exporté aux collecteurs (DBINV_COLLECT_ID, lu par un processus fils)" 1 \
    "$(collect_run_begin oracle > /dev/null; bash -c 'echo "${DBINV_COLLECT_ID:-}"' | grep -cE '^COLL_ID_[0-9]{8}_[0-9]{6}$')"
check "moteur en majuscules" ORACLE "$(field 2 "${line}")"
check "début = heure du collect_id" "$(cr_stamp_to_date "${cid#COLL_ID_}")" "$(field 3 "${line}")"
check "cibles : lignes actives distinctes" 2 "$(field 5 "${line}")"
check "aucune en échec" 0 "$(field 6 "${line}")"

echo "== Cibles en échec, par moteur"
line="$(passage oracle $'PRD;SAP;h1:1521/ORCL\nPRD;SAP;h1:1521/ORCL2\nDEV;SAP;h3:1521/PAY\nDEV;SAP;h4:1521/HR\nmalformed' \
    $'h1:1521/ORCL2\nPAY : ORA-00942: table or view does not exist\nPAY : droit manquant sur SYS.X\nORCL22 : ORA-1\n')"
check "oracle : EZCONNECT entier ou « service : », une fois par cible, ligne mal formée comptée" 3 "$(field 6 "${line}")"
line="$(passage mssql $'PRD;P;a.test:1433\nDEV;F;b.test:1434\nTST;F;c.test\nTST;F;d.test:1435' \
    $'b.test,1434 | (contrôle de connexion) | Login timeout\nc.test,1433 | x.sql | Msg 297\nc.test,1433 | y.sql | Msg 297\nd.test,14350 | x.sql | m\n')"
check "mssql : « hôte,port » (1433 par défaut), sans confondre 1435 et 14350" 2 "$(field 6 "${line}")"
line="$(passage postgres $'PRD;F;p1:5432\nPRD;F;p2:5432\nPRD;F;p3:5432' $'p1:5432\np2:5432/appdb\np3:54321\n')"
check "postgres : « hôte:port » ou « hôte:port/base »" 2 "$(field 6 "${line}")"

echo "== Archive et purge"
c="${T}/collect"
printf 'x\n' > "${c}/mssql_hosts.csv"; printf 'y\n' > "${c}/mssql_collect_run.csv"; printf 'z\n' > "${c}/oracle_hosts.csv"
archive_run mssql COLL_ID_20261221_020000 'mssql*.csv'
check "archive dans collect/mssql/<collect_id>/, CSV du moteur seulement" \
    "mssql_collect_run.csv mssql_hosts.csv" "$(ls "${c}/mssql/COLL_ID_20261221_020000" | tr '\n' ' ' | sed 's/ $//')"
mkdir -p "${c}/mssql/COLL_ID_20261001_020000" "${c}/mssql/COLL_ID_20261101_020000" \
         "${c}/mssql/COLL_ID_20261125_020000" "${c}/oracle/COLL_ID_20261001_020000" \
         "${c}/261001020000" "${c}/261210020000" "${c}/CHL" "${c}/2610010200001"
old="$(date -d '-40 days' '+%Y%m%d%H%M' 2>/dev/null || date -v-40d '+%Y%m%d%H%M')"
for d in mssql/COLL_ID_20261001_020000 mssql/COLL_ID_20261101_020000 oracle/COLL_ID_20261001_020000 \
         261001020000 CHL 2610010200001; do
    touch -t "${old}" "${c}/${d}"
done
# Le passage courant est vieux de 40 jours (collecte en panne) : il reste.
purge_archives mssql COLL_ID_20261101_020000
present() { [[ -d "${c}/$1" ]] && echo present || echo absent; }
check "archive mssql de plus de 30 jours : supprimée" absent "$(present mssql/COLL_ID_20261001_020000)"
check "archive du passage courant, même vieille : gardée" present "$(present mssql/COLL_ID_20261101_020000)"
check "archive mssql récente : gardée" present "$(present mssql/COLL_ID_20261125_020000)"
check "archive d'un autre moteur : intacte" present "$(present oracle/COLL_ID_20261001_020000)"
check "ancien dossier yymmddHHMMSS de plus de 30 jours : supprimé" absent "$(present 261001020000)"
check "ancien dossier yymmddHHMMSS récent : gardé" present "$(present 261210020000)"
check "autre dossier (CHL, 13 chiffres) : intact" "present present" "$(present CHL) $(present 2610010200001)"
purge_archives oracle ""
check "passage courant inconnu : archives du moteur non purgées" present "$(present oracle/COLL_ID_20261001_020000)"

echo
if ((fails)); then echo "ÉCHEC : ${fails} contrôle(s) en échec"; exit 1; fi
echo "OK : tous les contrôles passent"
