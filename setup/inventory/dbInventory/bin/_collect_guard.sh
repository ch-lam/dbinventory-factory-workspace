#!/bin/bash
# =============================================================================
# _collect_guard.sh — le passage que portent les CSV, et le refus d'un passage
# retiré AVANT toute écriture (#24)
# À sourcer après avoir positionné SCRIPT_DIR (et, pour collect_guard,
# SQLCL_ARGS par dbinv_sqlcl_args, et une fonction log).
#
# Pourquoi avant : load_info_<moteur>.sh commence par TRUNCATE, du DDL validé
# aussitôt. Si register_from_staging refuse ensuite le passage (ORA-20803), le
# ROLLBACK n'annule que les LOAD : le staging du moteur reste VIDE, et un
# recalcul du jour (#23) effacerait les faits du moteur. Le refus de
# register_run reste le second rempart.
#
# Fonctions :
#   collect_id_of_csv <dossier> <moteur>
#       Le collect_id que register_from_staging enregistrera pour ces CSV :
#       celui des métadonnées (<moteur>_collect_run.csv) si elles ont une seule
#       ligne et concordent avec les données, sinon le plus grand collect_id
#       de <moteur>_hosts.csv (1re colonne). Vide si aucun.
#   collect_guard <moteur>
#       Lit au journal le statut du passage des CSV de collect/ (fonction
#       pkg_dbinv_collect_run.run_status, en lecture seule). Rend :
#         0  passage absent du journal, ou non RETIRED, ou aucun collect_id ;
#         3  passage RETIRED : message (quand, qui, pourquoi), rien n'est écrit ;
#         1  lecture du journal impossible : rien n'est écrit non plus.
#   collect_guard_subject <code>
#       Le sujet du mail d'erreur d'un refus, sans le préfixe « dbInventory
#       <MOTEUR> — » : le loader l'envoie avec son send_error_mail, comme ses
#       autres échecs (un refus sous cron ne doit pas être muet).
#
# Outillage portable (AGENTS.md) : SQLcl lit son stdin dans un vrai fichier
# vide, son script lui est passé en chemin Windows sous Git Bash (cygpath -m),
# avec -Dorg.jline.terminal.provider=dumb. Aucun argument ne commence par « / ».
# =============================================================================

# 1re colonne de chaque ligne non vide d'un CSV, guillemets ôtés.
guard_first_fields() {
    tr -d '\r' < "$1" | sed -n 's/^"\{0,1\}\([^",]*\)"\{0,1\},.*/\1/p' | grep -v '^$' || true
}

collect_id_of_csv() {
    local dir="$1" engine="$2" anchor="" meta_id="" meta_rows=0
    if [[ -f "${dir}/${engine}_hosts.csv" ]]; then
        # max() d'Oracle sur un varchar2 en NLS_COMP BINARY : l'ordre de LC_ALL=C.
        anchor="$(guard_first_fields "${dir}/${engine}_hosts.csv" | LC_ALL=C sort | tail -1)"
    fi
    if [[ -f "${dir}/${engine}_collect_run.csv" ]]; then
        meta_rows="$(tr -d '\r' < "${dir}/${engine}_collect_run.csv" | grep -c . || true)"
        meta_id="$(guard_first_fields "${dir}/${engine}_collect_run.csv" | LC_ALL=C sort | tail -1)"
    fi
    if [[ "${meta_rows}" -eq 1 && -n "${meta_id}" && ( -z "${anchor}" || "${anchor}" == "${meta_id}" ) ]]; then
        printf '%s' "${meta_id}"
    else
        printf '%s' "${anchor}"
    fi
}

guard_to_win() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

collect_guard() {
    local engine="$1" engine_uc cid cid_sql work rc=0 out status at by reason
    engine_uc="$(printf '%s' "${engine}" | tr '[:lower:]' '[:upper:]')"
    cid="$(collect_id_of_csv "${SCRIPT_DIR}/../collect" "${engine}")"
    if [[ -z "${cid}" ]]; then
        log "Aucun collect_id dans collect/${engine}_hosts.csv : rien à vérifier au journal."
        return 0
    fi
    cid_sql="${cid//\'/\'\'}"

    work="$(mktemp -d)"
    : > "${work}/empty_stdin"
    cat > "${work}/guard.sql" <<SQL
-- collect_guard:status
whenever sqlerror exit failure
set define off
set feedback off
set heading off
set linesize 4000
set serveroutput on
declare
   l_status varchar2(16);
begin
   l_status := pkg_dbinv_collect_run.run_status('${engine_uc}', '${cid_sql}');
   dbms_output.put_line('RUN_STATUS=' || nvl(l_status, 'UNKNOWN'));
   if l_status = 'RETIRED' then
      for r in ( select to_char(retired_at, 'YYYY-MM-DD HH24:MI:SS') retired_at, retired_by,
                        replace(replace(retired_reason, chr(13), ' '), chr(10), ' ') retired_reason
                   from collect_run
                  where engine = '${engine_uc}' and collect_id = '${cid_sql}' ) loop
         dbms_output.put_line('RETIRED_AT=' || r.retired_at);
         dbms_output.put_line('RETIRED_BY=' || r.retired_by);
         dbms_output.put_line('RETIRED_REASON=' || r.retired_reason);
      end loop;
   end if;
end;
/
exit
SQL
    JAVA_TOOL_OPTIONS="-Duser.language=en -Dorg.jline.terminal.provider=dumb" \
        sql "${SQLCL_ARGS[@]}" @"$(guard_to_win "${work}/guard.sql")" \
            < "${work}/empty_stdin" > "${work}/out" 2>&1 || rc=$?
    out="$(grep -v 'Picked up JAVA_TOOL_OPTIONS' "${work}/out" | tr -d '\r')"
    rm -rf "${work}"

    # Une ligne RUN_STATUS est la preuve que la lecture a abouti : SQLcl peut
    # rendre 0 sur une IOException (Git Bash), et une raison de retrait peut
    # citer un ORA- sans que la lecture ait échoué.
    status="$(printf '%s\n' "${out}" | sed -n 's/^RUN_STATUS=//p' | tail -1 | sed 's/ *$//')"
    if [[ "${rc}" -ne 0 || -z "${status}" ]] || grep -q 'IOException' <<< "${out}"; then
        printf '%s\n' "${out}" >&2
        log "ERREUR: lecture du journal impossible pour le passage ${engine_uc} ${cid} (SQLcl code ${rc})."
        log "  pkg_dbinv_collect_run.run_status et collect_run (V__011) sont requis dans la base visée."
        log "  Rien n'a été chargé : le staging ${engine_uc} et le journal sont inchangés."
        return 1
    fi

    if [[ "${status}" == "RETIRED" ]]; then
        at="$(printf '%s\n' "${out}" | sed -n 's/^RETIRED_AT=//p' | tail -1 | sed 's/ *$//')"
        by="$(printf '%s\n' "${out}" | sed -n 's/^RETIRED_BY=//p' | tail -1 | sed 's/ *$//')"
        reason="$(printf '%s\n' "${out}" | sed -n 's/^RETIRED_REASON=//p' | tail -1 | sed 's/ *$//')"
        log "ERREUR: le passage ${cid} du moteur ${engine_uc} a été retiré le ${at:-?} par ${by:-?} : ${reason:-sans raison} ; il ne se recharge pas."
        log "  Rien n'a été chargé : le staging ${engine_uc} et le journal sont inchangés."
        log "  collect/${engine}_*.csv portent ce passage : y remettre un passage valide (archive collect/${engine}/<collect_id>/) ou attendre la prochaine collecte."
        return 3
    fi

    log "Passage ${engine_uc} ${cid} : ${status} au journal, chargement autorisé."
    return 0
}

collect_guard_subject() {
    case "$1" in
        3) printf '%s' "passage retiré, chargement refusé" ;;
        *) printf '%s' "journal des passages illisible, chargement refusé" ;;
    esac
}
