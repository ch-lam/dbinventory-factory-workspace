-- V__010 : neutralise V__009 (#18, epopee #14).
-- Incident du 2026-12-14 : la MR !13 (#18) a ete fusionnee dans main par erreur, a la place de !18 (#20),
-- et le pipeline a applique V__009 en DEV. #18 est mise de cote jusqu'au banc d'essai : la fusion est
-- annulee dans main (revert), mais V__009 est appliquee en DEV et ne se retire ni ne se modifie
-- (somme de controle enregistree). Cette migration remet donc la base dans l'etat d'avant #18.
-- La regle est desactivee et non supprimee : elle garde son historique, et T_003 ne controle que les
-- regles actives. Les descriptions des deux regles de logins reprennent le texte de V__003.
-- La reprise de #18 reactivera la regle par un V__ a elle (active = 1, descriptions de V__009),
-- jamais en touchant V__009 ni V__010.
set serveroutput on
whenever sqlerror exit failure rollback

declare
   l_rows pls_integer;
begin
   update ref_control_rule
      set active = 0
    where rule_code = 'MSSQL_COLLECT_ACCOUNT_NOT_SYSADMIN';
   l_rows := sql%rowcount;
   if l_rows <> 1 then
      raise_application_error( -20010, 'V__010: 1 ligne attendue pour MSSQL_COLLECT_ACCOUNT_NOT_SYSADMIN, ' || l_rows || ' trouvee(s)' );
   end if;
   update ref_control_rule
      set description = 'is_expiration_checked must be 1 for sysadmin logins. Scope: sysadmin logins only; sa and monitoring are exempt (service accounts of the inventory itself).'
    where rule_code = 'MSSQL_LOGIN_SYSADMIN_EXPIRATION';
   l_rows := sql%rowcount;
   if l_rows <> 1 then
      raise_application_error( -20010, 'V__010: 1 ligne attendue pour MSSQL_LOGIN_SYSADMIN_EXPIRATION, ' || l_rows || ' trouvee(s)' );
   end if;
   update ref_control_rule
      set description = 'is_policy_checked must be 1. Scope: non-sysadmin logins only; sa and monitoring are exempt.'
    where rule_code = 'MSSQL_LOGIN_POLICY_CHECKED';
   l_rows := sql%rowcount;
   if l_rows <> 1 then
      raise_application_error( -20010, 'V__010: 1 ligne attendue pour MSSQL_LOGIN_POLICY_CHECKED, ' || l_rows || ' trouvee(s)' );
   end if;
end;
/
commit;
