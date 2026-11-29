create or replace package body pkg_dbinv_security as

   function actor return varchar2 is
   begin
      return nvl(sys_context('APEX$SESSION', 'APP_USER'), user);
   end actor;


   function normalize ( p_username varchar2 ) return varchar2 is
   begin
      return upper(trim(p_username));
   end normalize;


   -- ---------------------------------------------------------------------
   -- Who calls (#8)
   -- ---------------------------------------------------------------------
   function in_apex_session return boolean is
   begin
      return sys_context('APEX$SESSION', 'APP_SESSION') is not null;
   end in_apex_session;


   -- TRUE when the caller is an APEX session whose user holds ADMIN twice:
   -- as a dynamic group of the session (what the authorization schemes test)
   -- and in the tables (still active, still in an ADMIN group), so that an
   -- administrator removed during their session loses the package at once.
   function caller_is_admin return boolean is
      l_session number;
      l_user    varchar2(32767);
      l_n       pls_integer;
   begin
      l_session := to_number(sys_context('APEX$SESSION', 'APP_SESSION'));
      l_user    := normalize(sys_context('APEX$SESSION', 'APP_USER'));
      if l_session is null or l_user is null or l_user = 'NOBODY' then
         return false;
      end if;

      select count(*)
        into l_n
        from apex_workspace_session_groups sg
       where sg.apex_session_id = l_session
         and upper(sg.group_name) = 'ADMIN';
      if l_n = 0 then
         return false;
      end if;

      select count(*)
        into l_n
        from ref_security_user u
       where u.username = l_user
         and u.active = 1
         and exists ( select null
                        from ref_security_user_group ug
                        join ref_security_group g on g.group_id = ug.group_id
                        join ref_security_role r on r.role_id = g.role_id
                       where ug.user_id = u.user_id
                         and r.role_code = 'ADMIN' );
      return l_n > 0;
   end caller_is_admin;


   procedure require_admin is
   begin
      if not caller_is_admin then
         raise_application_error(-20710,
            'Action réservée au rôle ADMIN, depuis une session de l''application.');
      end if;
   end require_admin;


   -- set_password and set_active stay open to scripts run outside APEX (the
   -- DEMO fixtures); inside an APEX session they are ADMIN only, like the rest.
   procedure require_admin_in_session is
   begin
      if in_apex_session and not caller_is_admin then
         raise_application_error(-20710,
            'Action réservée au rôle ADMIN, depuis une session de l''application.');
      end if;
   end require_admin_in_session;


   -- ---------------------------------------------------------------------
   -- Last-administrator guard
   -- ---------------------------------------------------------------------
   -- Locks the ADMIN groups until the end of the transaction: two
   -- administrators who disable each other at the same moment are serialised,
   -- and the second one sees the first one's change when it counts.
   procedure lock_admin_groups is
      type t_ids is table of number;
      l_ids t_ids;
   begin
      select g.group_id
        bulk collect into l_ids
        from ref_security_group g
        join ref_security_role r on r.role_id = g.role_id
       where r.role_code = 'ADMIN'
         for update of g.group_id;
   end lock_admin_groups;


   -- Called after the change, inside the same transaction: the caller rolls
   -- back to its savepoint when this raises.
   procedure check_admin_left is
      l_n pls_integer;
   begin
      select count(*)
        into l_n
        from ref_security_user u
       where u.active = 1
         and exists ( select null
                        from ref_security_user_group ug
                        join ref_security_group g on g.group_id = ug.group_id
                        join ref_security_role r on r.role_id = g.role_id
                       where ug.user_id = u.user_id
                         and r.role_code = 'ADMIN' );
      if l_n = 0 then
         raise_application_error(-20715,
            'Refusé : ce changement ne laisserait aucun utilisateur actif avec le rôle ADMIN, '
            || 'et plus personne ne pourrait administrer l''application. '
            || 'Donnez d''abord le groupe ADMIN à un autre utilisateur actif.');
      end if;
   end check_admin_left;


   -- ---------------------------------------------------------------------
   -- Helpers of the administration procedures
   -- ---------------------------------------------------------------------
   procedure check_active_flag ( p_active number ) is
   begin
      if p_active is null or p_active not in ( 0, 1 ) then
         raise_application_error(-20702, 'Active flag must be 0 or 1, not ' || nvl(to_char(p_active), 'null') || '.');
      end if;
   end check_active_flag;


   -- 'A:B:C' -> the codes, trimmed and in upper case; -20716 if one of them
   -- is not a group.
   function group_codes ( p_group_codes varchar2 ) return apex_t_varchar2 is
      l_parts   apex_t_varchar2;
      l_codes   apex_t_varchar2 := apex_t_varchar2();
      l_unknown varchar2(4000);
   begin
      if p_group_codes is null then
         return l_codes;
      end if;
      l_parts := apex_string.split(p_group_codes, ':');
      for i in 1 .. l_parts.count loop
         if trim(l_parts(i)) is not null then
            l_codes.extend;
            l_codes(l_codes.count) := upper(trim(l_parts(i)));
         end if;
      end loop;

      select listagg(c.column_value, ', ') within group ( order by c.column_value )
        into l_unknown
        from table(l_codes) c
       where not exists ( select null
                            from ref_security_group g
                           where g.group_code = c.column_value );
      if l_unknown is not null then
         raise_application_error(-20716, 'Groupe inconnu : ' || l_unknown || '.');
      end if;
      return l_codes;
   end group_codes;


   -- Exactly the groups of p_codes for the user: removes the others, adds
   -- the missing ones.
   procedure apply_groups ( p_user_id number, p_codes apex_t_varchar2 ) is
   begin
      delete from ref_security_user_group ug
       where ug.user_id = p_user_id
         and ug.group_id not in ( select g.group_id
                                    from ref_security_group g
                                   where g.group_code in ( select c.column_value from table(p_codes) c ) );

      insert into ref_security_user_group ( user_id, group_id )
      select p_user_id, g.group_id
        from ref_security_group g
       where g.group_code in ( select c.column_value from table(p_codes) c )
         and not exists ( select null
                            from ref_security_user_group x
                           where x.user_id = p_user_id
                             and x.group_id = g.group_id );
   end apply_groups;


   -- Locks the user's row; -20701 if unknown.
   procedure lock_user ( p_user varchar2, p_user_id out number, p_active out number ) is
   begin
      select user_id, active
        into p_user_id, p_active
        from ref_security_user
       where username = p_user
         for update;
   exception
      when no_data_found then
         raise_application_error(-20701, 'Unknown user: ' || p_user || '.');
   end lock_user;


   -- ---------------------------------------------------------------------
   -- hash_password -- the copy in V__007 must stay identical
   -- ---------------------------------------------------------------------
   function hash_password ( p_password varchar2, p_salt raw ) return raw is
      l_pwd raw(32767) := utl_i18n.string_to_raw(p_password, 'AL32UTF8');
      l_h   raw(64);
   begin
      l_h := sys.dbms_crypto.hash(utl_raw.concat(p_salt, l_pwd), sys.dbms_crypto.hash_sh512);
      for i in 2 .. c_iterations loop
         l_h := sys.dbms_crypto.hash(utl_raw.concat(l_h, p_salt, l_pwd), sys.dbms_crypto.hash_sh512);
      end loop;
      return l_h;
   end hash_password;


   -- ---------------------------------------------------------------------
   -- authenticate
   -- ---------------------------------------------------------------------
   function authenticate ( p_username varchar2, p_password varchar2 ) return boolean is
      l_hash   ref_security_user.password_hash%type;
      l_salt   ref_security_user.password_salt%type;
      l_active ref_security_user.active%type;
      l_found  boolean := true;
      l_try    raw(64);
      l_user   varchar2(32767);
   begin
      -- A private function cannot be called from SQL (PLS-00231): the name is
      -- normalised here, then bound.
      l_user := normalize(p_username);
      begin
         select password_hash, password_salt, active
           into l_hash, l_salt, l_active
           from ref_security_user
          where username = l_user;
      exception
         when no_data_found then
            l_found := false;
      end;

      -- The fingerprint is computed in every case, against a throwaway salt
      -- when there is nothing to compare with: a refusal takes as long as an
      -- acceptance, so the response time does not reveal which names exist.
      l_try := hash_password(nvl(p_password, ' '),
                             nvl(l_salt, sys.dbms_crypto.randombytes(16)));

      if l_found
         and l_active = 1
         and l_hash is not null
         and p_password is not null
         and utl_raw.compare(l_try, l_hash) = 0
      then
         return true;
      end if;
      return false;
   exception
      when others then
         -- An unexpected error is a refusal, never an open door; the trace
         -- goes to the APEX debug log.
         apex_debug.error('pkg_dbinv_security.authenticate: %s', sqlerrm);
         return false;
   end authenticate;


   -- ---------------------------------------------------------------------
   -- user_roles
   -- ---------------------------------------------------------------------
   function user_roles ( p_username varchar2 ) return varchar2 is
      l_roles varchar2(4000);
      l_user  varchar2(32767) := normalize(p_username);
   begin
      select listagg(distinct r.role_code, ',') within group ( order by r.role_code )
        into l_roles
        from ref_security_user u
        join ref_security_user_group ug on ug.user_id = u.user_id
        join ref_security_group g on g.group_id = ug.group_id
        join ref_security_role r on r.role_id = g.role_id
       where u.username = l_user;
      return l_roles;
   end user_roles;


   -- ---------------------------------------------------------------------
   -- post_authenticate
   -- ---------------------------------------------------------------------
   procedure post_authenticate is
      l_roles apex_t_varchar2;
      l_user  varchar2(32767) := normalize(v('APP_USER'));
   begin
      select distinct r.role_code
        bulk collect into l_roles
        from ref_security_user u
        join ref_security_user_group ug on ug.user_id = u.user_id
        join ref_security_group g on g.group_id = ug.group_id
        join ref_security_role r on r.role_id = g.role_id
       where u.username = l_user
         and u.active = 1;

      -- No role: nothing is enabled, and the application-level scheme any-role
      -- refuses every page with "accès refusé : aucun rôle".
      if l_roles.count > 0 then
         apex_authorization.enable_dynamic_groups(p_group_names => l_roles);
      end if;
   end post_authenticate;


   -- ---------------------------------------------------------------------
   -- set_password / set_active
   -- ---------------------------------------------------------------------
   procedure set_password ( p_username varchar2, p_password varchar2 ) is
      l_salt  raw(16);
      l_hash  raw(64);
      l_user  varchar2(32767) := normalize(p_username);
      l_actor varchar2(32767) := actor;
   begin
      require_admin_in_session;

      if p_password is not null then
         l_salt := sys.dbms_crypto.randombytes(16);
         l_hash := hash_password(p_password, l_salt);
      end if;

      update ref_security_user
         set password_hash = l_hash,
             password_salt = l_salt,
             updated_by    = l_actor,
             updated_date  = sysdate
       where username = l_user;

      if sql%rowcount = 0 then
         raise_application_error(-20701, 'Unknown user: ' || l_user || '.');
      end if;
   end set_password;


   procedure set_active ( p_username varchar2, p_active number ) is
      l_user  varchar2(32767) := normalize(p_username);
      l_actor varchar2(32767) := actor;
      l_rows  pls_integer;
   begin
      savepoint pkg_sec_set_active;
      require_admin_in_session;
      check_active_flag(p_active);
      lock_admin_groups;

      update ref_security_user
         set active       = p_active,
             updated_by   = l_actor,
             updated_date = sysdate
       where username = l_user;
      l_rows := sql%rowcount;

      if l_rows = 0 then
         raise_application_error(-20701, 'Unknown user: ' || l_user || '.');
      end if;
      -- Only a deactivation can remove the last administrator: an activation
      -- is never refused for a state it did not cause.
      if p_active = 0 then
         check_admin_left;
      end if;
   exception
      when others then
         rollback to pkg_sec_set_active;
         raise;
   end set_active;


   -- ---------------------------------------------------------------------
   -- create_user
   -- ---------------------------------------------------------------------
   procedure create_user ( p_username     varchar2,
                           p_password     varchar2,
                           p_active       number,
                           p_group_codes  varchar2 ) is
      l_user  varchar2(32767) := normalize(p_username);
      l_actor varchar2(32767) := actor;
      l_codes apex_t_varchar2;
      l_id    number;
      l_n     pls_integer;
      l_salt  raw(16);
      l_hash  raw(64);
   begin
      savepoint pkg_sec_create_user;
      require_admin;

      if l_user is null then
         raise_application_error(-20711, 'Le nom de l''utilisateur est obligatoire.');
      end if;
      if length(l_user) > 100 then
         raise_application_error(-20711, 'Le nom de l''utilisateur dépasse 100 caractères.');
      end if;
      if p_password is null then
         raise_application_error(-20713, 'Un mot de passe est obligatoire pour créer un utilisateur.');
      end if;
      check_active_flag(p_active);
      l_codes := group_codes(p_group_codes);

      select count(*) into l_n from ref_security_user where username = l_user;
      if l_n > 0 then
         raise_application_error(-20712, 'L''utilisateur ' || l_user || ' existe déjà.');
      end if;

      l_salt := sys.dbms_crypto.randombytes(16);
      l_hash := hash_password(p_password, l_salt);

      insert into ref_security_user ( username, password_hash, password_salt, active, created_by )
      values ( l_user, l_hash, l_salt, p_active, l_actor )
      returning user_id into l_id;

      apply_groups(l_id, l_codes);
   exception
      when dup_val_on_index then
         -- Created by someone else between the count and the insert.
         rollback to pkg_sec_create_user;
         raise_application_error(-20712, 'L''utilisateur ' || l_user || ' existe déjà.');
      when others then
         rollback to pkg_sec_create_user;
         raise;
   end create_user;


   -- ---------------------------------------------------------------------
   -- update_user
   -- ---------------------------------------------------------------------
   procedure update_user ( p_username      varchar2,
                           p_new_password  varchar2,
                           p_active        number,
                           p_group_codes   varchar2 ) is
      l_user   varchar2(32767) := normalize(p_username);
      l_actor  varchar2(32767) := actor;
      l_codes  apex_t_varchar2;
      l_id     number;
      l_was    number;
      l_salt   raw(16);
      l_hash   raw(64);
   begin
      savepoint pkg_sec_update_user;
      require_admin;
      check_active_flag(p_active);
      l_codes := group_codes(p_group_codes);
      lock_admin_groups;
      lock_user(l_user, l_id, l_was);

      -- Decision of the owner (2026-11-29): reactivating means a new password.
      if l_was = 0 and p_active = 1 and p_new_password is null then
         raise_application_error(-20714,
            l_user || ' : un nouveau mot de passe est obligatoire pour réactiver un utilisateur.');
      end if;

      if p_new_password is not null then
         l_salt := sys.dbms_crypto.randombytes(16);
         l_hash := hash_password(p_new_password, l_salt);
         update ref_security_user
            set password_hash = l_hash,
                password_salt = l_salt
          where user_id = l_id;
      end if;

      update ref_security_user
         set active       = p_active,
             updated_by   = l_actor,
             updated_date = sysdate
       where user_id = l_id;

      apply_groups(l_id, l_codes);
      check_admin_left;
   exception
      when others then
         rollback to pkg_sec_update_user;
         raise;
   end update_user;


   -- ---------------------------------------------------------------------
   -- set_user_groups
   -- ---------------------------------------------------------------------
   procedure set_user_groups ( p_username varchar2, p_group_codes varchar2 ) is
      l_user  varchar2(32767) := normalize(p_username);
      l_actor varchar2(32767) := actor;
      l_codes apex_t_varchar2;
      l_id    number;
      l_was   number;
   begin
      savepoint pkg_sec_set_user_groups;
      require_admin;
      l_codes := group_codes(p_group_codes);
      lock_admin_groups;
      lock_user(l_user, l_id, l_was);

      apply_groups(l_id, l_codes);

      -- The list shows the last change of a user: groups included.
      update ref_security_user
         set updated_by   = l_actor,
             updated_date = sysdate
       where user_id = l_id;

      check_admin_left;
   exception
      when others then
         rollback to pkg_sec_set_user_groups;
         raise;
   end set_user_groups;


   -- ---------------------------------------------------------------------
   -- set_ad_group_name
   -- ---------------------------------------------------------------------
   procedure set_ad_group_name ( p_group_code varchar2, p_ad_group_name varchar2 ) is
      l_code  varchar2(32767) := upper(trim(p_group_code));
      l_name  varchar2(32767) := trim(p_ad_group_name);
      l_upper varchar2(32767);
      l_actor varchar2(32767) := actor;
      l_id    number;
      l_other ref_security_group.group_code%type;
   begin
      savepoint pkg_sec_set_ad_group_name;
      require_admin;

      begin
         select group_id
           into l_id
           from ref_security_group
          where group_code = l_code
            for update;
      exception
         when no_data_found then
            raise_application_error(-20716, 'Groupe inconnu : ' || l_code || '.');
      end;

      if length(l_name) > 256 then
         raise_application_error(-20717, 'Le nom AD dépasse 256 caractères.');
      end if;

      if l_name is not null then
         -- Directory names are case-insensitive: GRPAD_X and grpad_x are one group.
         l_upper := upper(l_name);
         select max(group_code)
           into l_other
           from ref_security_group
          where upper(ad_group_name) = l_upper
            and group_id <> l_id;
         if l_other is not null then
            raise_application_error(-20717,
               'Le nom AD ' || l_name || ' est déjà celui du groupe ' || l_other || '.');
         end if;
      end if;

      update ref_security_group
         set ad_group_name = l_name,
             updated_by    = l_actor,
             updated_date  = sysdate
       where group_id = l_id;
   exception
      when dup_val_on_index then
         rollback to pkg_sec_set_ad_group_name;
         raise_application_error(-20717, 'Le nom AD ' || l_name || ' est déjà pris par un autre groupe.');
      when others then
         rollback to pkg_sec_set_ad_group_name;
         raise;
   end set_ad_group_name;

end pkg_dbinv_security;
/
