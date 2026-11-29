-- =============================================================================
-- demo_security_accounts.sql — comptes de démonstration de l'application 110
-- =============================================================================
-- Lancé par load_fixtures.sh, et lançable seul, après la migration V__007 et le
-- package pkg_dbinv_security :
--
--   sql -S -name DEMO_DBINVENTORY_dbinventory @fixtures/demo_security_accounts.sql
--
-- Il pose un état, il ne l'ajoute pas : rejoué, il remet les mêmes comptes dans
-- le même état, sans erreur.
--
--   TEST_INFRA, TEST_DBA, TEST_RSSI,   actifs, mot de passe <UTILISATEUR>#123,
--   TEST_DPO, TEST_ADMIN               chacun dans le groupe de son rôle (V__007)
--   TEST_NO_ROLE                       actif, aucun groupe : « accès refusé »
--   TEST_INACTIVE                      inactif, groupe DBA : refusé à la connexion
--   TEST_DBA_RSSI                      actif, groupes DBA et RSSI : les rôles se
--                                      cumulent (séparation des tâches, #9)
--
-- Le mot de passe <UTILISATEUR>#123 est une convention décidée par le
-- responsable pour DEMO, où seule compte la séparation des rôles : ce n'est pas
-- un secret. C'est aussi pourquoi ce script refuse toute autre base que DEMO, en
-- lisant la base elle-même (v_environment_identity), pas le nom de la
-- connexion : en DEV, ces comptes restent inactifs et sans mot de passe.
--
-- Les mots de passe passent par pkg_dbinv_security.set_password, l'API réelle :
-- le contrôle fixtures/checks/T_006_security_accounts.sql vérifie ensuite que
-- authenticate les accepte.
-- =============================================================================
set serveroutput on size unlimited
set feedback off
whenever sqlerror exit failure rollback

prompt Comptes de demonstration (application 110)

declare
   l_service varchar2(200 char);

   procedure ensure_user ( p_username varchar2 ) is
   begin
      merge into ref_security_user t
      using ( select p_username username from dual ) s
      on ( t.username = s.username )
      when not matched then insert ( username, active ) values ( s.username, 0 );
   end ensure_user;

   -- Exactly the groups given, no more: a rerun removes what a previous
   -- version of this script, or a demo session, may have added.
   procedure set_groups ( p_username varchar2, p_roles sys.odcivarchar2list ) is
   begin
      delete from ref_security_user_group ug
       where ug.user_id = ( select user_id from ref_security_user where username = p_username )
         and ug.group_id not in ( select g.group_id
                                    from ref_security_group g
                                    join ref_security_role r on r.role_id = g.role_id
                                   where r.role_code in ( select column_value from table(p_roles) ) );

      insert into ref_security_user_group ( user_id, group_id )
      select u.user_id, g.group_id
        from ref_security_user u
        cross join ref_security_group g
        join ref_security_role r on r.role_id = g.role_id
       where u.username = p_username
         and r.role_code in ( select column_value from table(p_roles) )
         and not exists ( select null from ref_security_user_group x
                           where x.user_id = u.user_id and x.group_id = g.group_id );
   end set_groups;

   procedure account ( p_username varchar2, p_active number, p_roles sys.odcivarchar2list ) is
   begin
      ensure_user(p_username);
      set_groups(p_username, p_roles);
      pkg_dbinv_security.set_password(p_username, p_username || '#123');
      pkg_dbinv_security.set_active(p_username, p_active);
      dbms_output.put_line('  ' || rpad(p_username, 15) || ' actif=' || p_active
                           || ' roles=' || nvl(pkg_dbinv_security.user_roles(p_username), '(aucun)'));
   end account;
begin
   select value into l_service from v_environment_identity where name = 'Service name';
   if upper(l_service) not like '%DEMO%' then
      raise_application_error(-20990,
         'demo_security_accounts.sql : la base « ' || l_service || ' » n''est pas DEMO. '
         || 'Ces comptes portent un mot de passe connu : ils ne s''activent qu''en DEMO.');
   end if;

   account('TEST_INFRA',    1, sys.odcivarchar2list('INFRA'));
   account('TEST_DBA',      1, sys.odcivarchar2list('DBA'));
   account('TEST_RSSI',     1, sys.odcivarchar2list('RSSI'));
   account('TEST_DPO',      1, sys.odcivarchar2list('DPO'));
   account('TEST_ADMIN',    1, sys.odcivarchar2list('ADMIN'));
   account('TEST_NO_ROLE',  1, sys.odcivarchar2list());
   account('TEST_INACTIVE', 0, sys.odcivarchar2list('DBA'));
   account('TEST_DBA_RSSI', 1, sys.odcivarchar2list('DBA', 'RSSI'));
   commit;
end;
/

exit
