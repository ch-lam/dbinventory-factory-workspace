#!/bin/bash
# =============================================================================
# load_fixtures  –  Génère le jeu de démonstration, le charge, et lance l'ETL
#
# Prérequis : node 18+, SQLcl 22+, une connexion SQLcl nommée vers la base cible
#
# Enchaîne exactement la chaîne de production :
#
#   generate.mjs  ->  collect/*.csv  ->  load_info_*.sh  ->  staging
#                                              -> pkg_dbinv_inventory.load_all
#                                              -> pkg_dbinv_scoring.load_all
#
# Les loaders ne sont PAS contournés : c'est le seul moyen de vérifier que les
# CSV produits ont bien la forme que le chargement positionnel attend. Un
# générateur validé contre sa propre idée du format ne prouverait rien.
#
# DANGER : le chargement commence par TRUNCATE sur toutes les tables de staging,
# et vide entièrement les 7 tables de faits (fact_*, toutes dates) et le journal
# des passages (collect_run) avant l'ETL.
# Sur le dev, cela effacerait des collectes et un historique que cette machine
# ne sait pas rejouer. D'où les deux garde-fous ci-dessous, dont un qui interroge la base
# elle-même plutôt que de croire le nom de la connexion.
#
# Usage : load_fixtures.sh [connexion_sqlcl] [--force]
#         load_fixtures.sh [connexion_sqlcl] [--force] --second-run mssql|postgres
#         Défaut : DEMO_DBINVENTORY_dbinventory
#
# --second-run <moteur> : sur un jeu déjà chargé, charge un SECOND PASSAGE du
# moteur (#24) : même jour, autre collect_id (COLL_ID_<date>_140000), première
# cible du périmètre injoignable (generate.mjs --second-run). Il passe par
# load_info_<moteur>.sh, qui l'enregistre LOADED au journal (le premier passe
# SUPERSEDED) et l'archive, puis relance l'ETL à la date du jeu, qui remplace
# le snapshot de cette date (#23). Rien d'autre n'est touché : ni les autres
# moteurs, ni le périmètre, ni les faits d'une autre date. Le jeu complet se
# remet en place en relançant ce script sans l'option.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_DIR="${REPO_DIR}/setup/inventory/dbInventory/bin"
COLLECT_DIR="${REPO_DIR}/setup/inventory/dbInventory/collect"

# Appels SQLcl : stdin depuis un vrai fichier, JLine en mode dumb, chemins
# convertis. Sans ce helper, SQLcl repond « java.io.IOException: Fonction
# incorrecte » a la place du resultat, et rend 0.
source "${SCRIPT_DIR}/sqlcl.sh"

DB_CONN="DEMO_DBINVENTORY_dbinventory"
FORCE=0
SECOND_RUN=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force)      FORCE=1 ;;
        --second-run)
            SECOND_RUN="${2:-}"; shift
            if [[ "${SECOND_RUN}" != mssql && "${SECOND_RUN}" != postgres ]]; then
                echo "ERREUR: --second-run attend mssql ou postgres." >&2; exit 2
            fi
            ;;
        -*)           echo "ERREUR: option inconnue : $1" >&2; exit 2 ;;
        *)            DB_CONN="$1" ;;
    esac
    shift
done

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

# ETL inventaire puis scoring, à la date du jeu ($1). La date de snapshot est
# passée EXPLICITEMENT. Avec le défaut trunc(sysdate), la fraîcheur des
# sauvegardes, les fins de support et data_age_days dériveraient chaque jour,
# et le fichier de résultats attendus serait faux dès le lendemain de sa capture.
# whenever sqlerror exit failure : un ETL en erreur doit arreter la chaine,
# sinon check_baseline.sh capturerait une reference sur une base a moitie
# chargee.
run_etl() {
    local snapshot="$1" etl_sql rc=0
    log "ETL inventaire puis scoring, au ${snapshot}..."
    etl_sql="$(mktemp)"
    cat > "${etl_sql}" <<SQL
whenever sqlerror exit failure rollback
set feedback off
begin
   pkg_dbinv_inventory.load_all(to_date('${snapshot}', 'YYYY-MM-DD'));
   pkg_dbinv_scoring.load_all(to_date('${snapshot}', 'YYYY-MM-DD'));
   commit;
end;
/
exit
SQL
    sqlcl_run "${DB_CONN}" "${etl_sql}" || rc=$?
    rm -f "${etl_sql}"
    if [[ "${rc}" -ne 0 ]]; then
        echo "ERREUR: l ETL a echoue (code ${rc}). Rien n a ete capture." >&2
        exit 1
    fi
}

# ── Garde-fou 1 : le nom de la connexion ─────────────────────────────────────
if [[ "${DB_CONN}" != *DEMO* && "${FORCE}" -ne 1 ]]; then
    echo "ERREUR: « ${DB_CONN} » ne ressemble pas à une connexion de démonstration." >&2
    echo "  Ce script fait TRUNCATE sur toutes les tables de staging et vide les tables" >&2
    echo "  de faits (fact_*, toutes dates) et le journal des passages avant de charger." >&2
    echo "  Relancez avec --force si c'est réellement l'intention." >&2
    exit 2
fi

# ── Garde-fou 2 : ce que dit la base, pas ce que dit le nom ──────────────────
# Le nom d'une connexion SQLcl est déclaratif : rien ne garantit qu'il pointe
# où il prétend. v_environment_identity, elle, est lue dans la base cible.
log "Vérification de l'identité de la base cible..."
IDENT_SQL="$(mktemp)"
trap 'rm -f "${IDENT_SQL}"' EXIT
cat > "${IDENT_SQL}" <<'SQL'
set feedback off
set heading off
set pagesize 0
set termout on
select value from v_environment_identity where name = 'Service name';
exit
SQL
SERVICE="$(sqlcl_run "${DB_CONN}" "${IDENT_SQL}" \
           | tr -d '\r' | grep -v '^[[:space:]]*$' | head -1 || true)"
# SQLcl remplit la ligne jusqu'au linesize : sans ce rognage, le nom du service
# traîne une vingtaine d'espaces et les messages d'erreur deviennent illisibles.
SERVICE="$(echo "${SERVICE}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"

if [[ -z "${SERVICE}" ]]; then
    echo "ERREUR: impossible de lire v_environment_identity sur « ${DB_CONN} »." >&2
    echo "  Le modèle est-il installé ? (database/dbinventory/migrate.sh <conn>, ou X_000 hors factory)" >&2
    exit 1
fi
log "Base cible : ${SERVICE}"
# Comparaison en majuscules : le service se nomme « pdbd_demoinventory », et un
# garde-fou qui laisse passer selon la casse ne garde rien.
if [[ "${SERVICE^^}" != *DEMO* && "${FORCE}" -ne 1 ]]; then
    echo "ERREUR: le service « ${SERVICE} » n'est pas une base de démonstration." >&2
    echo "  La connexion « ${DB_CONN} » ne pointe pas où son nom le laisse croire." >&2
    exit 2
fi

# Le require se fait depuis SCRIPT_DIR, en chemin relatif : sous Git Bash, node
# est un binaire Windows et ne resout pas « /g/... ». Le sous-shell garde le
# repertoire courant du script intact.
SNAPSHOT="$(cd "${SCRIPT_DIR}" && node -e "process.stdout.write(require('./world.json').snapshotDate)")"
log "Date de snapshot : ${SNAPSHOT}"

# ── Second passage d'un moteur (#24) ─────────────────────────────────────────
# Produit dans un dossier temporaire, jamais dans out/ (la référence). Seuls
# les CSV du moteur sont remplacés dans collect/ : le loader les charge par la
# chaîne réelle, journal et archive compris.
if [[ -n "${SECOND_RUN}" ]]; then
    SECOND_DIR="$(mktemp -d)"
    trap 'rm -f "${IDENT_SQL}"; rm -rf "${SECOND_DIR}"' EXIT
    log "Génération du second passage ${SECOND_RUN}..."
    node "${SCRIPT_DIR}/generate.mjs" "${SECOND_DIR}" --second-run "${SECOND_RUN}"
    mkdir -p "${COLLECT_DIR}"
    # Les CSV du moteur d'avant sont gardés de côté : un chargement en échec
    # (passage RETIRED refusé, erreur de LOAD) les remet en place, comme
    # rollback_collect.sh, pour que collect/ décrive encore le staging.
    BEFORE_DIR="${SECOND_DIR}/collect_before"
    mkdir -p "${BEFORE_DIR}"
    shopt -s nullglob
    BEFORE_FILES=( "${COLLECT_DIR}/${SECOND_RUN}"_*.csv )
    shopt -u nullglob
    if [[ ${#BEFORE_FILES[@]} -gt 0 ]]; then cp -p "${BEFORE_FILES[@]}" "${BEFORE_DIR}/"; fi
    rm -f "${COLLECT_DIR}/${SECOND_RUN}"_*.csv
    cp "${SECOND_DIR}/${SECOND_RUN}"_*.csv "${COLLECT_DIR}/"
    export DBINVENTORY_CONN_NAME="${DB_CONN}"
    log "Chargement du second passage ${SECOND_RUN}..."
    LOAD_RC=0
    ( cd "${BIN_DIR}" && "./load_info_${SECOND_RUN}.sh" ) || LOAD_RC=$?
    if [[ "${LOAD_RC}" -ne 0 ]]; then
        rm -f "${COLLECT_DIR}/${SECOND_RUN}"_*.csv
        if [[ ${#BEFORE_FILES[@]} -gt 0 ]]; then cp -p "${BEFORE_DIR}/${SECOND_RUN}"_*.csv "${COLLECT_DIR}/"; fi
        echo "ERREUR: le chargement du second passage ${SECOND_RUN} a échoué (code ${LOAD_RC})." >&2
        echo "  collect/${SECOND_RUN}_*.csv : les ${#BEFORE_FILES[@]} fichier(s) d'avant sont remis en place." >&2
        if [[ "${LOAD_RC}" -eq 3 ]]; then
            echo "  Passage RETIRED refusé avant toute écriture : staging et journal inchangés." >&2
        else
            echo "  Le staging ${SECOND_RUN} peut être vide ou partiel (le loader commence par TRUNCATE)." >&2
            echo "  Recharger le passage d'avant : cd ${BIN_DIR} && DBINVENTORY_ARCHIVE=0 DBINVENTORY_CONN_NAME=${DB_CONN} ./load_info_${SECOND_RUN}.sh" >&2
        fi
        echo "  L ETL n a pas tourné." >&2
        exit 1
    fi
    run_etl "${SNAPSHOT}"
    log "Terminé. Journal : select * from collect_run order by engine, loaded_at;"
    exit 0
fi

# ── Génération ───────────────────────────────────────────────────────────────
log "Génération des CSV..."
node "${SCRIPT_DIR}/generate.mjs" "${SCRIPT_DIR}/out"

# Les loaders lisent ../collect/<table>.csv en relatif depuis bin/. On y dépose
# les fichiers générés plutôt que de modifier les loaders : c'est la chaîne
# réelle qu'on veut exercer, chemins compris.
log "Dépôt des CSV dans ${COLLECT_DIR}..."
mkdir -p "${COLLECT_DIR}"
rm -f "${COLLECT_DIR}"/*.csv
cp "${SCRIPT_DIR}/out"/*.csv "${COLLECT_DIR}/"

# ── Périmètre de collecte ────────────────────────────────────────────────────
# Les *_collect_list sont VIDES sur une base fraîchement installée : aucune
# migration ne les alimente, c'est la discovery qui les remplit une fois qu'un
# humain a tranché. Sans elles, v_discovery_status ne peut rendre que NEW,
# NOT_SEEN est structurellement vide, et gen_collect_lists.sh n'a rien à
# régénérer — donc la moitié de ce que ce jeu doit démontrer n'existe pas.
#
# On les amorce depuis les .lst que generate.mjs vient d'écrire, par le script
# prévu pour ça, plutôt qu'en SQL écrit ici : c'est la chaîne réelle, jouée à
# l'envers. Le TRUNCATE est nécessaire, bootstrap n'émettant que des MERGE :
# une entrée laissée par une génération précédente survivrait au changement de
# parc et se présenterait en NOT_SEEN sans raison.
export DBINVENTORY_CONN_NAME="${DB_CONN}"
log "Amorçage du périmètre depuis les .lst générés..."
PERIM_SQL="$(mktemp)"
{
    echo "whenever sqlerror exit failure rollback"
    echo "truncate table oracle_collect_list;"
    echo "truncate table mssql_collect_list;"
    echo "truncate table postgres_collect_list;"
    "${BIN_DIR}/bootstrap_collect_lists.sh" "${SCRIPT_DIR}/out"
    echo "exit"
} > "${PERIM_SQL}"
PERIM_RC=0
sqlcl_run "${DB_CONN}" "${PERIM_SQL}" > /dev/null || PERIM_RC=$?
rm -f "${PERIM_SQL}"
if [[ "${PERIM_RC}" -ne 0 ]]; then
    echo "ERREUR: amorçage du périmètre impossible (code ${PERIM_RC})." >&2
    exit 1
fi

# ── Purge des faits ──────────────────────────────────────────────────────────
# L'ETL écrit les faits par MERGE, sans rien supprimer : un snapshot laissé par
# « Recompute Scoring » (page 70, daté du jour du recalcul) survivrait au
# rechargement, et à la date du jeu un objet sorti du jeu garderait son ancien
# finding. On vide donc les 7 tables de faits, toutes dates confondues, pour que
# le rechargement remette DEMO dans l'état exact du jeu. Avec --force aussi,
# comme le TRUNCATE du staging (décision du responsable, #22).
#
# Le journal des passages (collect_run, #24) est vidé avec eux : comme le
# staging, c'est une donnée d'exploitation, et les passages qu'il nommerait ne
# sont plus dans le staging. Les loaders y enregistrent ensuite les passages du
# jeu, un LOADED par moteur.
#
# Rien d'autre n'est touché : ref_* (dérogations, registre applicatif, comptes),
# dim_date, dim_* / ext_* et la discovery restent en place.
#
# DELETE plutôt que TRUNCATE (aucune FK ne vise ces tables, les deux
# marcheraient) : un TRUNCATE valide à chaque table, si bien qu'un échec au
# milieu laisserait la moitié des faits vidée ; les DELETE forment une seule
# transaction, annulée en entier par « rollback ». Et sql%rowcount donne le
# nombre de lignes supprimées pour le journal. Le volume d'un jeu de démo rend
# le coût du DELETE négligeable.
log "Purge des faits (7 tables, toutes dates) et du journal des passages..."
PURGE_SQL="$(mktemp)"
cat > "${PURGE_SQL}" <<'SQL'
whenever sqlerror exit failure rollback
set feedback off
set serveroutput on
declare
   procedure purge ( p_table in varchar2 ) is
   begin
      execute immediate 'delete from ' || p_table;
      dbms_output.put_line('  ' || rpad(p_table, 24) || sql%rowcount || ' ligne(s) supprimée(s)');
   end purge;
begin
   purge('fact_scoring');
   purge('fact_compliance');
   purge('fact_control_finding');
   purge('fact_config_parameter');
   purge('fact_instance_backup');
   purge('fact_backup');
   purge('fact_storage_capacity');
   purge('collect_run');
   commit;
end;
/
exit
SQL
PURGE_RC=0
sqlcl_run "${DB_CONN}" "${PURGE_SQL}" || PURGE_RC=$?
rm -f "${PURGE_SQL}"
if [[ "${PURGE_RC}" -ne 0 ]]; then
    echo "ERREUR: purge des faits impossible (code ${PURGE_RC}). L ETL n a pas tourne." >&2
    exit 1
fi

# ── Chargement ───────────────────────────────────────────────────────────────
cd "${BIN_DIR}"
for engine in oracle mssql postgres; do
    log "Chargement ${engine}..."
    ./load_info_${engine}.sh
done

# La discovery est une chaîne indépendante : aucune table commune avec
# l'inventaire, aucune clé étrangère entre les deux. Sa place ici tient à ce que
# les loaders sont ce qui valide la FORME des fichiers — une régression de
# format doit échouer avant qu'on dépense le temps de l'ETL.
#
# La date de run est celle du snapshot, pas trunc(sysdate) : sinon disc_run
# change de date chaque jour et la référence est fausse le lendemain.
log "Chargement discovery (run du ${SNAPSHOT})..."
./load_info_discovery.sh "${SNAPSHOT}"

# ── ETL ──────────────────────────────────────────────────────────────────────
run_etl "${SNAPSHOT}"

# ── Triage ───────────────────────────────────────────────────────────────────
# Les décisions humaines s'appliquent en dernier : elles ont besoin des
# identifiants que le chargement de la discovery vient de créer, et elles
# passent par l'API réelle (set_triage), pas par un UPDATE de circonstance.
# C'est le seul exercice que cette procédure ait jamais eu.
log "Décisions de triage de la discovery..."
TRIAGE_RC=0
sqlcl_run "${DB_CONN}" "${SCRIPT_DIR}/out/discovery_triage.sql" || TRIAGE_RC=$?
if [[ "${TRIAGE_RC}" -ne 0 ]]; then
    echo "ERREUR: les decisions de triage ont echoue (code ${TRIAGE_RC})." >&2
    exit 1
fi

# ── Registre applicatif ──────────────────────────────────────────────────────
# Après l'ETL, parce que le rattachement vise dim_host, dim_instance et
# dim_database : ces identifiants n'existent qu'une fois l'inventaire construit.
# Le script est un no-op si le registre est déjà peuplé — il se saisit, il ne se
# collecte pas, et un rechargement des fixtures n'a pas à écraser une saisie.
log "Registre applicatif de démonstration..."
APPS_RC=0
sqlcl_run "${DB_CONN}" "${SCRIPT_DIR}/out/demo_applications.sql" || APPS_RC=$?
if [[ "${APPS_RC}" -ne 0 ]]; then
    echo "ERREUR: le chargement du registre applicatif a echoue (code ${APPS_RC})." >&2
    exit 1
fi

# ── Comptes de démonstration ─────────────────────────────────────────────────
# Active les TEST_<ROLE> livrés inactifs par V__007, avec le mot de passe
# <UTILISATEUR>#123 (convention DEMO du responsable), et crée TEST_NO_ROLE,
# TEST_INACTIVE et TEST_DBA_RSSI. Indépendant du parc : le script se lance
# aussi seul, et se rejoue sans erreur. Il refuse une base qui n'est pas DEMO.
log "Comptes de démonstration de l'application..."
USERS_RC=0
sqlcl_run "${DB_CONN}" "${SCRIPT_DIR}/demo_security_accounts.sql" || USERS_RC=$?
if [[ "${USERS_RC}" -ne 0 ]]; then
    echo "ERREUR: la pose des comptes de demonstration a echoue (code ${USERS_RC})." >&2
    exit 1
fi

log "Terminé. Assertions : ./fixtures/check_baseline.sh ${DB_CONN}"
