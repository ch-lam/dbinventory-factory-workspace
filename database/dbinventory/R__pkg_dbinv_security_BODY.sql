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
   begin
      if p_active is null or p_active not in ( 0, 1 ) then
         raise_application_error(-20702, 'Active flag must be 0 or 1, not ' || nvl(to_char(p_active), 'null') || '.');
      end if;

      update ref_security_user
         set active       = p_active,
             updated_by   = l_actor,
             updated_date = sysdate
       where username = l_user;

      if sql%rowcount = 0 then
         raise_application_error(-20701, 'Unknown user: ' || l_user || '.');
      end if;
   end set_active;

end pkg_dbinv_security;
/
