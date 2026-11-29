-- =============================================================================
-- T_007 — l'administration des utilisateurs refuse tout appel hors ADMIN (#8)
-- =============================================================================
-- Se joue sur la base de démonstration, après fixtures/load_fixtures.sh :
--
--   sql -S -name DEMO_DBINVENTORY_dbinventory @fixtures/checks/T_007_security_admin_guard.sql
--
-- N'écrit rien : chaque appel est refusé avant toute écriture, et le script finit
-- par un rollback. Il compare en plus une empreinte des tables de sécurité avant
-- et après les appels.
--
-- Ce qu'il prouve : hors d'une session APEX qui porte le rôle ADMIN (ici, une
-- session SQLcl, même sous le propriétaire du schéma), create_user,
-- update_user, set_user_groups et set_ad_group_name lèvent -20710. C'est le
-- contrôle du package du critère 9 ; celui des pages (schémas d'autorisation)
-- et le cas d'une session APEX ADMIN se recettent dans le navigateur.
-- =============================================================================
set serveroutput on size unlimited
set feedback off
whenever sqlerror exit failure rollback

prompt T_007 - administration des utilisateurs : refus hors session ADMIN

declare
   l_checks pls_integer := 0;
   l_failed pls_integer := 0;
   l_before varchar2(4000);
   l_after  varchar2(4000);

   function fingerprint return varchar2 is
      l_fp varchar2(4000);
   begin
      select ( select count(*) || ':' || nvl(sum(active), 0) || ':' || nvl(to_char(max(updated_date), 'yyyymmddhh24miss'), '-')
                 from ref_security_user )
             || '/' || ( select count(*) from ref_security_user_group )
             || '/' || ( select count(ad_group_name) || ':' || nvl(to_char(max(updated_date), 'yyyymmddhh24miss'), '-')
                           from ref_security_group )
        into l_fp
        from dual;
      return l_fp;
   end fingerprint;

   procedure check_refused ( p_what varchar2, p_code number, p_sqlcode number, p_sqlerrm varchar2 ) is
   begin
      l_checks := l_checks + 1;
      if p_sqlcode = p_code then
         dbms_output.put_line('  ok   : ' || p_what || ' refuse (' || p_sqlcode || ')');
      else
         l_failed := l_failed + 1;
         dbms_output.put_line('  ECHEC: ' || p_what || ' -- attendu ' || p_code || ', lu '
                              || nvl(to_char(p_sqlcode), 'aucune erreur') || ' ' || p_sqlerrm);
      end if;
   end check_refused;
begin
   l_before := fingerprint;

   begin
      pkg_dbinv_security.create_user('T007_NOBODY', 'T007_NOBODY#123', 1, 'DBINVENTORY_ADMIN');
      check_refused('create_user', -20710, null, null);
   exception
      when others then check_refused('create_user', -20710, sqlcode, sqlerrm);
   end;

   begin
      pkg_dbinv_security.update_user('TEST_DBA', 'T007#123', 1, 'DBINVENTORY_ADMIN');
      check_refused('update_user', -20710, null, null);
   exception
      when others then check_refused('update_user', -20710, sqlcode, sqlerrm);
   end;

   begin
      pkg_dbinv_security.set_user_groups('TEST_DBA', 'DBINVENTORY_ADMIN');
      check_refused('set_user_groups', -20710, null, null);
   exception
      when others then check_refused('set_user_groups', -20710, sqlcode, sqlerrm);
   end;

   begin
      pkg_dbinv_security.set_ad_group_name('DBINVENTORY_ADMIN', 'T007_AD_GROUP');
      check_refused('set_ad_group_name', -20710, null, null);
   exception
      when others then check_refused('set_ad_group_name', -20710, sqlcode, sqlerrm);
   end;

   l_after := fingerprint;
   l_checks := l_checks + 1;
   if l_after = l_before then
      dbms_output.put_line('  ok   : aucune ligne changee (' || l_after || ')');
   else
      l_failed := l_failed + 1;
      dbms_output.put_line('  ECHEC: les tables de securite ont change : ' || l_before || ' -> ' || l_after);
   end if;

   dbms_output.put_line('T_007 : ' || l_checks || ' verification(s), ' || l_failed || ' echec(s).');
   if l_failed > 0 then
      raise_application_error(-20907, 'T_007 : ' || l_failed || ' verification(s) en echec.');
   end if;
end;
/

rollback;
exit
