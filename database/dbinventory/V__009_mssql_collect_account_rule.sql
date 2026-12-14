-- V__009 : le scoring MSSQL ne dispense plus le compte de collecte `monitoring` (#18, epopee #14).
-- Nouvelle regle MSSQL_COLLECT_ACCOUNT_NOT_SYSADMIN, sur le modele de MSSQL_SA_DISABLED (V__003),
-- et descriptions des deux regles de logins corrigees : seul sa reste exempte.
-- V__003 reste intact. Colonnes renseignees par V__003 pour ce controle : origin 'HOUSE'
-- (benchmark_code null), nis2_domain_code 'ACCESS' ; benchmark_ref n'est jamais renseigne.
set serveroutput on
whenever sqlerror exit failure rollback

insert into ref_control_rule ( rule_code, control_code, entity_type, item_key_label, title, description, severity,
                               origin, benchmark_code, nis2_domain_code )
   values ( 'MSSQL_COLLECT_ACCOUNT_NOT_SYSADMIN', 'MSSQL_LOGINS', 'INSTANCE', 'login name',
            'Collect accounts must not be sysadmin',
            'The collect accounts of dbInventory and Zabbix (monitoring, chl_monitoring) must not be sysadmin: is_sysadmin = 0, or is_disabled = 1 (a disabled account can no longer be used). One row per account present on the instance.',
            'HIGH', 'HOUSE', null, 'ACCESS' );

declare
   l_rows pls_integer;
begin
   update ref_control_rule
      set description = 'is_expiration_checked must be 1 for sysadmin logins. Scope: sysadmin logins only; sa is exempt (built-in account, judged by its own rules).'
    where rule_code = 'MSSQL_LOGIN_SYSADMIN_EXPIRATION';
   l_rows := sql%rowcount;
   if l_rows <> 1 then
      raise_application_error( -20009, 'V__009: 1 ligne attendue pour MSSQL_LOGIN_SYSADMIN_EXPIRATION, ' || l_rows || ' trouvee(s)' );
   end if;
   update ref_control_rule
      set description = 'is_policy_checked must be 1. Scope: non-sysadmin logins only; sa is exempt.'
    where rule_code = 'MSSQL_LOGIN_POLICY_CHECKED';
   l_rows := sql%rowcount;
   if l_rows <> 1 then
      raise_application_error( -20009, 'V__009: 1 ligne attendue pour MSSQL_LOGIN_POLICY_CHECKED, ' || l_rows || ' trouvee(s)' );
   end if;
end;
/
commit;
