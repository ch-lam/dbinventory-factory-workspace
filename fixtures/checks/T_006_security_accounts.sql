-- =============================================================================
-- T_006 — connexion sur ref_security_user (pkg_dbinv_security)
-- =============================================================================
-- Se joue sur la base de démonstration, APRÈS fixtures/load_fixtures.sh (ou
-- fixtures/demo_security_accounts.sql seul) :
--
--   sql -S -name DEMO_DBINVENTORY_dbinventory @fixtures/checks/T_006_security_accounts.sql
--
-- N'écrit rien : authenticate et user_roles ne font que lire.
--
-- Ce qu'il prouve :
--   1. authenticate accepte DBINVENTORY_ADMIN#123. Cette empreinte a été
--      calculée par V__007, avec sa propre copie de l'algorithme, puisque le
--      package n'existe pas quand les V__ passent sur une base neuve. Le package
--      l'accepte : les deux copies de hash_password concordent (sel, encodage,
--      nombre de tours). C'est la seule preuve de cette concordance.
--   2. authenticate accepte chaque TEST_<ROLE>#123, dont l'empreinte vient de
--      set_password, et quelle que soit la casse du nom.
--   3. il refuse un mauvais mot de passe, un mot de passe vide, un nom inconnu,
--      et TEST_INACTIVE avec son bon mot de passe.
--   4. les rôles : un par compte de test, aucun pour TEST_NO_ROLE, DBA et RSSI
--      pour TEST_DBA_RSSI, ADMIN pour DBINVENTORY_ADMIN.
--
-- Une vérification coûte un calcul d'empreinte (environ 0,4 s) : le test dure
-- quelques secondes.
-- =============================================================================
set serveroutput on size unlimited
set feedback off
whenever sqlerror exit failure rollback

prompt T_006 - connexion et roles des comptes de demonstration

declare
   l_checks pls_integer := 0;
   l_failed pls_integer := 0;

   procedure check_that ( p_what varchar2, p_ok boolean, p_detail varchar2 default null ) is
   begin
      l_checks := l_checks + 1;
      if p_ok then
         dbms_output.put_line('  ok   : ' || p_what);
      else
         l_failed := l_failed + 1;
         dbms_output.put_line('  ECHEC: ' || p_what || case when p_detail is not null then ' -- ' || p_detail end);
      end if;
   end check_that;

   procedure accepts ( p_username varchar2, p_password varchar2 ) is
   begin
      check_that('accepte ' || p_username,
                 pkg_dbinv_security.authenticate(p_username, p_password));
   end accepts;

   procedure refuses ( p_what varchar2, p_username varchar2, p_password varchar2 ) is
   begin
      check_that('refuse ' || p_what,
                 not pkg_dbinv_security.authenticate(p_username, p_password));
   end refuses;

   procedure has_roles ( p_username varchar2, p_expected varchar2 ) is
      l_roles varchar2(4000) := pkg_dbinv_security.user_roles(p_username);
   begin
      check_that('roles de ' || p_username || ' = ' || nvl(p_expected, '(aucun)'),
                 -- decode is SQL only (PLS-00204): two NULLs are equal here too.
                 l_roles = p_expected or ( l_roles is null and p_expected is null ),
                 'lu : ' || nvl(l_roles, '(aucun)'));
   end has_roles;
begin
   -- 1. The fingerprint written by V__007, accepted by the package.
   accepts('DBINVENTORY_ADMIN', 'DBINVENTORY_ADMIN#123');

   -- 2. Fingerprints written by set_password; the name is case-insensitive.
   for r in ( select column_value role_code
                from table(sys.odcivarchar2list('INFRA', 'DBA', 'RSSI', 'DPO', 'ADMIN')) ) loop
      accepts('TEST_' || r.role_code, 'TEST_' || r.role_code || '#123');
   end loop;
   accepts('TEST_NO_ROLE', 'TEST_NO_ROLE#123');
   accepts('TEST_DBA_RSSI', 'TEST_DBA_RSSI#123');
   check_that('accepte test_dba en minuscules',
              pkg_dbinv_security.authenticate('test_dba', 'TEST_DBA#123'));

   -- 3. Refusals, all the same FALSE.
   refuses('un mauvais mot de passe',          'DBINVENTORY_ADMIN', 'DBINVENTORY_ADMIN#124');
   refuses('un mot de passe en autre casse',   'TEST_DBA', 'test_dba#123');
   refuses('un mot de passe vide',             'TEST_DBA', null);
   refuses('un nom inconnu',                   'TEST_NOBODY', 'TEST_NOBODY#123');
   refuses('TEST_INACTIVE (inactif)',          'TEST_INACTIVE', 'TEST_INACTIVE#123');

   -- 4. Roles, through the groups.
   has_roles('DBINVENTORY_ADMIN', 'ADMIN');
   has_roles('TEST_INFRA', 'INFRA');
   has_roles('TEST_DBA', 'DBA');
   has_roles('TEST_RSSI', 'RSSI');
   has_roles('TEST_DPO', 'DPO');
   has_roles('TEST_ADMIN', 'ADMIN');
   has_roles('TEST_NO_ROLE', null);
   has_roles('TEST_INACTIVE', 'DBA');
   has_roles('TEST_DBA_RSSI', 'DBA,RSSI');

   dbms_output.put_line('T_006 : ' || l_checks || ' verification(s), ' || l_failed || ' echec(s).');
   if l_failed > 0 then
      raise_application_error(-20906, 'T_006 : ' || l_failed || ' verification(s) en echec.');
   end if;
end;
/

rollback;
exit
