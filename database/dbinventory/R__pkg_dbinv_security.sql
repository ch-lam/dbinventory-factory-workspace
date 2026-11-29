-- ============================================================================
-- R__pkg_dbinv_security.sql
-- ----------------------------------------------------------------------------
-- pkg_dbinv_security: sign-in of application 110 on ref_security_user, and the
-- roles of the session (ticket #7). Tables and their data: V__007.
--
-- APEX wiring (shared-components/authentications.apx, application.apx):
--   * authenticate is the function of the custom authentication scheme;
--   * post_authenticate is its post-authentication procedure: it enables the
--     role codes of the user's groups as APEX dynamic groups;
--   * application.apx reads them as the source of the "Is In Role or Group"
--     schemes (sourceForRoleOrGroupSchemes: authenticationScheme), and the
--     application is guarded by any-role: signed in without a role = refused.
--
-- The roles are read once, at sign-in. A change of groups takes effect at the
-- user's next sign-in.
--
-- Fingerprint: SHA-512 over a 16-byte random salt and the AL32UTF8 password,
-- iterated c_iterations times (detail in V__007, which computes the base
-- administrator's fingerprint with an inline copy of hash_password: keep both
-- identical; fixtures/checks/T_006_security_accounts.sql proves they agree).
-- Prerequisite: EXECUTE on SYS.DBMS_CRYPTO, granted directly to the schema.
-- ============================================================================

create or replace package pkg_dbinv_security as

   -- Rounds of SHA-512. Changing it invalidates every stored fingerprint, and
   -- the copy in V__007 is frozen: do not change it without a migration that
   -- resets the passwords.
   c_iterations constant pls_integer := 50000;

   -- Fingerprint of a password with a given salt (the algorithm above).
   function hash_password ( p_password varchar2, p_salt raw ) return raw;

   -- Function of the authentication scheme. TRUE only for an active user,
   -- with a password, whose fingerprint matches. The username is
   -- case-insensitive. Every refusal is the same FALSE: the sign-in page must
   -- not tell an unknown user from an inactive one or a wrong password.
   function authenticate ( p_username varchar2, p_password varchar2 ) return boolean;

   -- Post-authentication procedure: enables, for the session, the role codes
   -- (INFRA, DBA, RSSI, DPO, ADMIN) of the groups of APP_USER.
   procedure post_authenticate;

   -- Codes of the roles of a user, through their groups, comma-separated and
   -- sorted; null when none. Reads the tables, not the session.
   function user_roles ( p_username varchar2 ) return varchar2;

   -- Draws a new salt and stores the fingerprint of p_password. A null or
   -- empty password removes it: the user can no longer sign in.
   -- Does not commit. Raises -20701 for an unknown user.
   procedure set_password ( p_username varchar2, p_password varchar2 );

   -- p_active: 1 = may sign in, 0 = refused. Does not commit.
   -- Raises -20701 for an unknown user, -20702 for another value than 0 or 1.
   procedure set_active ( p_username varchar2, p_active number );

end pkg_dbinv_security;
/
