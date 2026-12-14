#!/bin/bash
# =============================================================================
# net_mode_probe_test.sh — test de la mesure du chiffrement réseau, sans base
#
# Un faux sqlplus en tête du PATH simule trois réponses (succès, ORA-12660,
# autre erreur) et vérifie : le mode rendu, l'absence d'erreur consignée pour
# ORA-12660, le sqlnet.ora dédié (ENCRYPTION_CLIENT = REJECTED, le reste repris,
# l'ancienne ligne retirée) et le mot de passe hors des arguments.
# Usage : bash test/net_mode_probe_test.sh
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin" "${WORK}/tns" "${WORK}/collect"
printf 'MONITORING_ORACLE_PASS=S3cretPass\n' > "${WORK}/.env"
printf 'NAMES.DIRECTORY_PATH = (TNSNAMES, EZCONNECT)\nsqlnet.encryption_client = REQUIRED\n  SQLNET.ENCRYPTION_CLIENT=ACCEPTED\n' > "${WORK}/tns/sqlnet.ora"

# Faux sqlplus : journalise ses arguments, lit stdin, répond selon FAKE_MODE.
cat > "${WORK}/bin/sqlplus" <<'FAKE'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_ARGS_LOG}"
printf '%s\n' "${TNS_ADMIN:-}" >> "${FAKE_TNS_LOG}"
cat > /dev/null
case "${FAKE_MODE}" in
    ok)      echo "NETMODE:OK" ;;
    ora12660) printf 'ERROR:\nORA-12660: Message 12660 not found\n' ;;
    other)   printf 'ERROR:\nORA-01017: invalid username/password\n' ;;
esac
FAKE
chmod +x "${WORK}/bin/sqlplus"
export PATH="${WORK}/bin:${PATH}"
export FAKE_ARGS_LOG="${WORK}/args.log" FAKE_TNS_LOG="${WORK}/tns.log"
: > "${FAKE_ARGS_LOG}"; : > "${FAKE_TNS_LOG}"

export DBINVENTORY_ENV_FILE="${WORK}/.env" TNS_ADMIN="${WORK}/tns"
# shellcheck source=../bin/get_info_oracle_common.sh
source "${HERE}/../bin/get_info_oracle_common.sh"
LIST_DIR="${WORK}/collect"

fails=0
check() { # <libellé> <attendu> <obtenu>
    if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1 : attendu '$2', obtenu '$3'"; fails=$((fails + 1)); fi
}

net_probe_dir_init
dir="${NET_PROBE_DIR}"
check "sqlnet.ora : ancienne ligne retirée" "0" "$(grep -ci 'ENCRYPTION_CLIENT *= *\(REQUIRED\|ACCEPTED\)' "${dir}/sqlnet.ora" || true)"
check "sqlnet.ora : REJECTED ajouté" "1" "$(grep -c '^SQLNET.ENCRYPTION_CLIENT = REJECTED$' "${dir}/sqlnet.ora")"
check "sqlnet.ora : reste repris" "1" "$(grep -c 'NAMES.DIRECTORY_PATH' "${dir}/sqlnet.ora")"

FAKE_MODE=ok       check "succès -> NOT_REQUIRED"  NOT_REQUIRED "$(FAKE_MODE=ok net_mode_probe h:1521/SVC1)"
FAKE_MODE=ora12660 check "ORA-12660 -> REQUIRED"   REQUIRED     "$(FAKE_MODE=ora12660 net_mode_probe h:1521/SVC1)"
check "ORA-12660 : rien dans error_db.lst" "no" "$([[ -s "${LIST_DIR}/error_db.lst" ]] && echo yes || echo no)"
check "autre erreur -> UNKNOWN" UNKNOWN "$(FAKE_MODE=other net_mode_probe h:1521/SVC1 2>/dev/null)"
check "autre erreur : consignée" "1" "$(grep -c 'SVC1 : mode de chiffrement réseau non mesuré (ORA-01017)' "${LIST_DIR}/error_db.lst")"
check "TNS_ADMIN dédié utilisé" "3" "$(grep -cFx "${dir}" "${FAKE_TNS_LOG}")"
check "mot de passe hors arguments" "0" "$(grep -c 'S3cretPass' "${FAKE_ARGS_LOG}" || true)"

rm -rf "${dir}"
(( fails == 0 )) && echo "Tous les contrôles passent." || { echo "${fails} échec(s)."; exit 1; }
