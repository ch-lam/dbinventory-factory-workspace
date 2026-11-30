#!/bin/bash
# =============================================================================
# get_info_sqlserver_security — collecte sécurité MSSQL
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=get_info_mssql_common
source "${SCRIPT_DIR}/get_info_mssql_common.sh"

init_temps mssql_security_auditlevel   mssql_security_configoptions \
           mssql_security_dbproperties mssql_security_encryption    \
           mssql_security_groups       mssql_security_guestconnect  \
           mssql_security_logins       mssql_security_orphanedusers \
           mssql_security_publicpermission mssql_security_registryinfo \
           mssql_security_sa           mssql_security_sqlserveraudit
rm -f "${LIST_DIR}/error_db.lst"

# ── Collecte par instance ─────────────────────────────────────────────────────
while IFS=';' read -r env license server; do
    # Le filtre en fin de boucle a déjà écarté commentaires et lignes vides : une
    # 3e colonne absente ici ne peut venir que d'une ligne mal formée (un
    # séparateur autre que ';'). L'ignorer en silence, c'est ne jamais collecter
    # la cible et ne jamais l'apprendre — c'est ce qui est arrivé à GINRHU.
    if [[ -z "${server:-}" ]]; then
        log_err "ligne de périmètre mal formée, attendu ENV;LICENCE;HOTE:PORT : ${env}${license:+;${license}}"
        continue
    fi
    host="${server%%:*}"
    # Même garde que dans get_info_mssql.sh : sans le ":port", ${server##*:}
    # rendrait le hostname, et la cible deviendrait "HOTE,HOTE".
    if [[ "${server}" == *:* ]]; then port="${server##*:}"; else port=1433; fi
    target="${host},${port}"
    log "Connexion : ${target} [${env}/${license}]"

    status_check "${target}" || { log_err "${target}" "(contrôle de connexion)"; continue; }

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getconfigoptions.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_configoptions_temp.csv" || log_err "${target}" "mssql_getconfigoptions.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getregistryinfo.sql" \
        | drop_lines "The system cannot find the file specified" \
        | drop_lines "introuvable" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_registryinfo_temp.csv" || log_err "${target}" "mssql_getregistryinfo.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getguestconnect.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_guestconnect_temp.csv" || log_err "${target}" "mssql_getguestconnect.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getorphanedusers.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_orphanedusers_temp.csv" || log_err "${target}" "mssql_getorphanedusers.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getdbproperties.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_dbproperties_temp.csv" || log_err "${target}" "mssql_getdbproperties.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getpublicperm.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_publicpermission_temp.csv" || log_err "${target}" "mssql_getpublicperm.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getgroups.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_groups_temp.csv" || log_err "${target}" "mssql_getgroups.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getlogins.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_logins_temp.csv" || log_err "${target}" "mssql_getlogins.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getauditlevel.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_auditlevel_temp.csv" || log_err "${target}" "mssql_getauditlevel.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getsainfo.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_sa_temp.csv" || log_err "${target}" "mssql_getsainfo.sql"

    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getsqlserveraudit.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_sqlserveraudit_temp.csv" || log_err "${target}" "mssql_getsqlserveraudit.sql"

    # Plus de filtre « Msg 207 » : la requête teste la version (voir le .sql).
    sqlcmd_run "${target}" "${SQL_DIR}/mssql_getencryption.sql" \
        | sed '/^[[:space:]]*$/! s/^/"'"${collect_id}"'","'"${host}"'",/' \
        >> "${LIST_DIR}/mssql_security_encryption_temp.csv" || log_err "${target}" "mssql_getencryption.sql"

done < <(grep -v '^\s*#' "${LIST_FILE}" | grep -v '^\s*$' | sort -u)

# ── Finalisation ──────────────────────────────────────────────────────────────
log "Finalisation..."
finalize_lst "${LIST_DIR}/mssql_security_auditlevel_temp.csv"       "${LIST_DIR}/mssql_security_auditlevel.csv"
finalize_lst "${LIST_DIR}/mssql_security_configoptions_temp.csv"    "${LIST_DIR}/mssql_security_configoptions.csv"
finalize_lst "${LIST_DIR}/mssql_security_dbproperties_temp.csv"     "${LIST_DIR}/mssql_security_dbproperties.csv"
finalize_lst "${LIST_DIR}/mssql_security_encryption_temp.csv"       "${LIST_DIR}/mssql_security_encryption.csv"
finalize_lst "${LIST_DIR}/mssql_security_groups_temp.csv"           "${LIST_DIR}/mssql_security_groups.csv"
finalize_lst "${LIST_DIR}/mssql_security_guestconnect_temp.csv"     "${LIST_DIR}/mssql_security_guestconnect.csv"
finalize_lst "${LIST_DIR}/mssql_security_logins_temp.csv"           "${LIST_DIR}/mssql_security_logins.csv"
finalize_lst "${LIST_DIR}/mssql_security_orphanedusers_temp.csv"    "${LIST_DIR}/mssql_security_orphanedusers.csv"
finalize_lst "${LIST_DIR}/mssql_security_publicpermission_temp.csv" "${LIST_DIR}/mssql_sec_pubperm.csv"
finalize_lst "${LIST_DIR}/mssql_security_registryinfo_temp.csv"     "${LIST_DIR}/mssql_security_registryinfo.csv"
finalize_lst "${LIST_DIR}/mssql_security_sa_temp.csv"               "${LIST_DIR}/mssql_security_sa.csv"
finalize_lst "${LIST_DIR}/mssql_security_sqlserveraudit_temp.csv"   "${LIST_DIR}/mssql_security_sqlserveraudit.csv"

report_errors "MSSQL inventory (sécurité): erreurs de connexion"
log "Terminé."
