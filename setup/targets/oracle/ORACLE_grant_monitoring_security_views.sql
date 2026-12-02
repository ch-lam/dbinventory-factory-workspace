/*
** Droits de lecture de la collecte securite dbInventory, sur une base existante.
** A lancer en SYS (dans chaque conteneur concerne sur une CDB). Relancable.
**
** SELECT_CATALOG_ROLE ne couvre ni SYS.DBA_USERS_WITH_DEFPWD ni
** SYS.AUDIT_UNIFIED_ENABLED_POLICIES : sans ces GRANT, la collecte de
** get_info_oracle_security.sh signale "droit manquant" (ORA-00942 sinon).
** Aucun autre droit : ni SELECT ANY DICTIONARY, ni AUDIT_VIEWER, ni role.
*/
whenever sqlerror exit failure
set serveroutput on

declare
   l_user varchar2(128);

   function exists_obj( p_owner varchar2, p_name varchar2 ) return boolean is
      n pls_integer;
   begin
      select count(*) into n from dba_objects
       where owner = p_owner and object_name = p_name and object_type in ( 'VIEW', 'TABLE' );
      return n > 0;
   end;

   procedure grant_read( p_owner varchar2, p_name varchar2 ) is
   begin
      if exists_obj( p_owner, p_name ) then
         execute immediate 'grant select on ' || p_owner || '.' || p_name || ' to ' || l_user;
         dbms_output.put_line( 'Lecture accordee sur ' || p_owner || '.' || p_name || ' a ' || l_user || '.' );
      else
         dbms_output.put_line( 'Saute : ' || p_owner || '.' || p_name || ' absent de ce conteneur.' );
      end if;
   end;
begin
   -- Meme recherche que ORACLE_network_encryption_audit.sql : le compte present.
   for u in ( select username from dba_users where username in ( 'C##MONITORING', 'MONITORING' )
               order by username ) loop
      l_user := u.username;
      grant_read( 'SYS', 'DBA_USERS_WITH_DEFPWD' );
      grant_read( 'SYS', 'AUDIT_UNIFIED_ENABLED_POLICIES' );
      grant_read( 'SYSTEM', 'HIST_SESSION_ENCRYPTION' );
   end loop;
   if l_user is null then
      dbms_output.put_line( 'ATTENTION : ni C##MONITORING ni MONITORING ici, aucun droit accorde.' );
   end if;
end;
/
