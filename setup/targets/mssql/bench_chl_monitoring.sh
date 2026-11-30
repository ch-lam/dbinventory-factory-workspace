#!/bin/bash
# Banc d'essai chl_monitoring : lance contre une instance SQL Server tous les checks
# Zabbix et toutes les requêtes de collecte dbInventory avec deux comptes (référence
# `monitoring`, candidat `chl_monitoring`) et signale chaque différence. LECTURE SEULE.
#
# Usage : BENCH_REF_USER=... BENCH_REF_PASS=... BENCH_CAND_USER=... BENCH_CAND_PASS=... \
#         bench_chl_monitoring.sh <hôte,port>
# Code retour : 0 sans écart, 1 avec écart, 2 erreur d'usage.
# Voir bench_chl_monitoring.md.

set -u
umask 077

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INV="${HERE}/../../inventory"
# Surcharges pour le test avec les faux (test/run_bench_test.sh).
CHECK_MSSQL="${BENCH_CHECK_MSSQL:-${INV}/dbMonitoring/bin/check_mssql.sh}"
PLUGIN="${BENCH_PLUGIN:-${INV}/dbMonitoring/bin/check_mssql_health.sh}"
INFO_BIN_DIR="${BENCH_INFO_BIN_DIR:-${INV}/dbInventory/bin}"
SQL_DIR="${BENCH_SQL_DIR:-${INFO_BIN_DIR}/sql}"
OUT_BASE="${BENCH_OUT_DIR:-./bench_results}"
CHECK_TIMEOUT="${BENCH_TIMEOUT:-180}"
# Dossier de sqlcmd (comme check_mssql.sh) ; surchargeable pour le test.
TOOLS_DIR="${BENCH_TOOLS_DIR:-/opt/mssql-tools18/bin}"
# Options de connexion ajoutées à chaque appel du plugin (ex. --method dbi), séparées par des espaces.
read -r -a PLUGIN_OPTS <<< "${BENCH_PLUGIN_OPTS:-}"

# Les 5 modes de check_mssql.sh (ceux de Zabbix), seuils par défaut.
ZBX_MODES="check_connect check_database_online check_database_sqlexpress_space_used \
check_database_diffbackup_age check_backup_jobs_failed"

# Modes de surveillance de check_mssql_health.sh (ConSol 3.0.2.2) : les `spec => '…'` des
# add_mode du plugin, SAUF ceux qui n'ont rien à comparer ou qui ne sont pas en lecture seule :
#   - list-*                       : listes de découverte, pas des checks ;
#   - create-monitoring-user, delete-monitoring-user : CRÉENT / SUPPRIMENT un compte (écriture) ;
#   - encode, decode               : utilitaires locaux, sans connexion ;
#   - sql, sql-runtime             : exécutent du SQL libre fourni par l'appelant ;
#   - aps-*                        : Microsoft Analytics Platform Services, hors parc.
HEALTH_MODES="connection-time cpu-busy io-busy full-scans connected-users transactions \
batch-requests latches-waits latches-wait-time locks-waits locks-timeouts locks-deadlocks \
sql-recompilations sql-initcompilations total-server-memory mem-pool-data-buffer-hit-ratio \
lazy-writes page-life-expectancy free-list-stalls checkpoint-pages database-online \
database-free database-data-free database-log-free database-free-details \
database-data-free-details database-log-free-details database-filegroup-free \
database-file-free database-size database-backup-age database-logbackup-age \
database-file-auto-growths database-logfile-auto-growths database-datafile-auto-growths \
database-file-auto-shrinks database-logfile-auto-shrinks database-datafile-auto-shrinks \
database-file-dbcc-shrinks availability-group-health failed-jobs jobs-enabled"

die() { printf 'bench_chl_monitoring: %s\n' "$*" >&2; exit 2; }

[ $# -eq 1 ] || die "usage : $0 <hôte,port>  (identifiants dans BENCH_REF_USER, BENCH_REF_PASS, BENCH_CAND_USER, BENCH_CAND_PASS)"
TARGET="$1"
for v in BENCH_REF_USER BENCH_REF_PASS BENCH_CAND_USER BENCH_CAND_PASS; do
    [ -n "${!v:-}" ] || die "variable d'environnement ${v} manquante"
done
[ -d "$TOOLS_DIR" ] && PATH="${TOOLS_DIR}:${PATH}"
command -v sqlcmd >/dev/null 2>&1 || die "sqlcmd introuvable (cherché dans ${TOOLS_DIR} puis dans le PATH : ${PATH})"
[ -f "$CHECK_MSSQL" ] || die "check_mssql.sh introuvable : ${CHECK_MSSQL}"
[ -f "$PLUGIN" ] || die "plugin introuvable : ${PLUGIN}"
[ -d "$SQL_DIR" ] || die "dossier SQL introuvable : ${SQL_DIR}"

HOST="${TARGET%%,*}"
PORT=""
[[ "$TARGET" == *,* ]] && PORT="${TARGET#*,}"
[ -n "$HOST" ] || die "cible invalide : ${TARGET}"
SAFE_TARGET="$(printf '%s' "$TARGET" | tr -c 'A-Za-z0-9._-' '_')"
OUT="${OUT_BASE}/$(date +%Y%m%d_%H%M%S)_${SAFE_TARGET}"
mkdir -p "${OUT}/ref" "${OUT}/cand" || die "impossible de créer ${OUT}"
CSV="${OUT}/resultats.csv"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# Retire les mots de passe de tout texte écrit ou affiché.
scrub() {
    local s; s="$(cat)"
    s="${s//"$BENCH_REF_PASS"/***}"
    s="${s//"$BENCH_CAND_PASS"/***}"
    printf '%s\n' "$s"
}
one_line() { tr '\r\n\t' '   ' | tr -s ' ' | cut -c1-200; }
csv_q() { local s="${1//\"/\"\"}"; printf '"%s"' "$s"; }

status_of() {
    case "$1" in 0) echo OK;; 1) echo WARNING;; 2) echo CRITICAL;; 3) echo UNKNOWN;; 124) echo TIMEOUT;; *) echo "CODE${1}";; esac
}
# Marqueur d'erreur dans une sortie : un droit qui manque s'y lit.
err_flag() {
    grep -qiE 'permission|denied|not authorized|autoris|Msg [0-9]+, Level|Login failed|cannot open|error' "$1" && echo "+ERR"
}

DIFFS=0
printf 'type;nom;resultat_reference;resultat_candidat;ecart;detail\n' > "$CSV"
printf '%-6s %-44s %-22s %-22s %s\n' TYPE CHECK REFERENCE CANDIDAT ECART

emit() { # type nom ref cand detail [force]
    local mark=""
    if [ "$3" != "$4" ] || [ -n "${6:-}" ]; then mark="ÉCART"; DIFFS=$((DIFFS + 1)); fi
    printf '%-6s %-44s %-22s %-22s %s\n' "$1" "$2" "$3" "$4" "$mark"
    [ -n "$mark" ] && [ -n "$5" ] && printf '         -> %s\n' "$5"
    { printf '%s;%s;%s;%s;%s;' "$1" "$2" "$3" "$4" "$mark"; csv_q "$5"; printf '\n'; } >> "$CSV"
}

# run_cmd <ref|cand> <nom> commande... : sortie dans OUT/<compte>/<nom>.txt,
# résultat dans la variable RES, première ligne de sortie dans MSG.
run_cmd() {
    local who="$1" name="$2"; shift 2
    local f="${OUT}/${who}/${name}.txt" rc
    timeout "$CHECK_TIMEOUT" "$@" > "${TMP}/raw" 2>&1 < /dev/null; rc=$?
    scrub < "${TMP}/raw" > "$f"
    RES="${rc}:$(status_of "$rc")$(err_flag "$f")"
    MSG="$(head -n 3 "$f" | one_line)"
}

# Affiche et enregistre la ligne d'un check, à partir de R_RES/R_MSG (référence) et C_RES/C_MSG (candidat).
pair_done() { # type nom
    emit "$1" "$2" "$R_RES" "$C_RES" "réf: ${R_MSG} | cand: ${C_MSG}"
}

# Fichiers d'état du plugin (deltas) : un dossier par compte sous le dossier temporaire du banc.
# Sans cela le plugin écrit dans /var/tmp/check_mssql_health, l'état que Zabbix utilise : faux
# pics, ou « cannot write status file » si les droits des fichiers changent. Séparés aussi pour
# que le candidat ne calcule pas son delta sur l'état laissé par la référence.
mkdir -p "${TMP}/state_ref" "${TMP}/state_cand" || die "impossible de créer les dossiers d'état"

PORT_ARGS=()
[ -n "$PORT" ] && PORT_ARGS=(--port "$PORT")

# 1. Les 5 modes de check_mssql.sh. Le mot de passe passe en argument (-p), comme sous Zabbix.
for mode in $ZBX_MODES; do
    run_cmd ref  "zbx_${mode}" bash "$CHECK_MSSQL" -m "$mode" -h "$TARGET" -u "$BENCH_REF_USER"  -p "$BENCH_REF_PASS";  R_RES="$RES"; R_MSG="$MSG"
    run_cmd cand "zbx_${mode}" bash "$CHECK_MSSQL" -m "$mode" -h "$TARGET" -u "$BENCH_CAND_USER" -p "$BENCH_CAND_PASS"; C_RES="$RES"; C_MSG="$MSG"
    pair_done ZBX "$mode"
done

# 2. Les modes du plugin check_mssql_health.sh.
PLUGIN_RUN=("$PLUGIN")
[ -x "$PLUGIN" ] || PLUGIN_RUN=(perl "$PLUGIN")
for mode in $HEALTH_MODES; do
    run_cmd ref  "health_${mode}" ${PLUGIN_RUN[@]+"${PLUGIN_RUN[@]}"} --hostname "$HOST" ${PORT_ARGS[@]+"${PORT_ARGS[@]}"} --username "$BENCH_REF_USER"  --password "$BENCH_REF_PASS"  --statefilesdir "${TMP}/state_ref" ${PLUGIN_OPTS[@]+"${PLUGIN_OPTS[@]}"} --mode "$mode"; R_RES="$RES"; R_MSG="$MSG"
    run_cmd cand "health_${mode}" ${PLUGIN_RUN[@]+"${PLUGIN_RUN[@]}"} --hostname "$HOST" ${PORT_ARGS[@]+"${PORT_ARGS[@]}"} --username "$BENCH_CAND_USER" --password "$BENCH_CAND_PASS" --statefilesdir "${TMP}/state_cand" ${PLUGIN_OPTS[@]+"${PLUGIN_OPTS[@]}"} --mode "$mode"; C_RES="$RES"; C_MSG="$MSG"
    pair_done HEALTH "$mode"
done

# 3. Les requêtes de collecte : chaque mssql_*.sql appelé par get_info_mssql*.sh, comme la
# collecte (-h-1 -W -w 999 -s",") plus -b -r1 : code retour fiable, erreurs sur stderr.
# Garde lecture seule : un fichier qui écrit hors table temporaire (#) n'est pas lancé.
WRITE_RE='(insert[[:space:]]+into|update[[:space:]]+[^ ]|delete[[:space:]]+from|drop[[:space:]]+(table|database|login|user|procedure)|create[[:space:]]+(table|database|login|user|procedure)|alter[[:space:]]|truncate|shutdown|reconfigure|exec(ute)?[[:space:]]+(master\.dbo\.)?xp_cmdshell|sp_addsrvrolemember)'
sql_files() {
    grep -ohE 'mssql_[A-Za-z0-9_]+\.sql' "$INFO_BIN_DIR"/get_info_mssql*.sh 2>/dev/null | sort -u
}
sql_run() { # who user pass file out
    local who="$1" user="$2" pass="$3" file="$4" base="$5"
    local o="${OUT}/${who}/${base}.out" e="${OUT}/${who}/${base}.err" rc
    SQLCMDPASSWORD="$pass" timeout "$CHECK_TIMEOUT" sqlcmd -b -r1 -U "$user" -S "$TARGET" -C \
        -i "$file" -h-1 -W -w 999 -s"," > "${TMP}/o" 2> "${TMP}/e" < /dev/null; rc=$?
    # Données : sans lignes vides ni "(n rows affected)", triées pour la comparaison.
    scrub < "${TMP}/o" | grep -vE '^[[:space:]]*$|^\([0-9]+ rows? affected\)' | LC_ALL=C sort > "$o"
    cat "${TMP}/e" | scrub | grep -v '^[[:space:]]*$' > "$e"
    # sans -r1 sur stdout, une erreur peut aussi s'y glisser : la garder dans le message.
    grep -E '^Msg [0-9]+' "$o" >> "$e" 2>/dev/null
    local n; n="$(wc -l < "$o" | tr -d ' ')"
    RES="rc=${rc} lignes=${n}"
    MSG="$(head -n 3 "$e" | one_line)"
    return 0
}
for name in $(sql_files); do
    f="${SQL_DIR}/${name}"
    [ -f "$f" ] || continue
    base="${name%.sql}"
    if grep -iE "$WRITE_RE" "$f" | grep -qv '#'; then
        emit SQL "$base" "REFUSE-ECRITURE" "NON-LANCE" "écriture hors table temporaire : non lancé" force
        continue
    fi
    sql_run ref  "$BENCH_REF_USER"  "$BENCH_REF_PASS"  "$f" "$base"; R_RES="$RES"; R_MSG="$MSG"
    sql_run cand "$BENCH_CAND_USER" "$BENCH_CAND_PASS" "$f" "$base"; C_RES="$RES"; C_MSG="$MSG"
    if [ "$R_RES" = "$C_RES" ] && ! cmp -s "${OUT}/ref/${base}.out" "${OUT}/cand/${base}.out"; then
        C_RES="${C_RES} CONTENU"
    fi
    pair_done SQL "$base"
done

printf '\nRésultats : %s\n' "$OUT"
if [ "$DIFFS" -eq 0 ]; then
    printf 'Aucun écart.\n'; exit 0
fi
printf '%d écart(s).\n' "$DIFFS"; exit 1
