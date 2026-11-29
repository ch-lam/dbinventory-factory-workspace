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
--
-- Administration (ticket #8, pages 10020 to 10023): create_user, update_user,
-- set_user_groups and set_ad_group_name. They refuse any call that does not
-- come from an APEX session holding the ADMIN role (-20710), and the pages do
-- no DML of their own. Roles and the group -> role mapping are frozen: nothing
-- here changes them. Last-administrator guard: no call may leave the table
-- without an active user who has the ADMIN role (-20715).
--
-- Error codes: -20701 unknown user, -20702 bad active flag, -20710 ADMIN
-- required, -20711 name missing, -20712 name taken, -20713 password missing at
-- creation, -20714 reactivation without a new password, -20715 last active
-- administrator, -20716 unknown group, -20717 AD name taken.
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
   -- Meant for scripts run outside APEX (fixtures/demo_security_accounts.sql):
   -- inside an APEX session it is refused without the ADMIN role (-20710).
   -- The pages use update_user.
   procedure set_password ( p_username varchar2, p_password varchar2 );

   -- p_active: 1 = may sign in, 0 = refused. Does not commit.
   -- Raises -20701 for an unknown user, -20702 for another value than 0 or 1,
   -- -20715 if it would leave no active administrator. Same use as
   -- set_password: inside an APEX session, ADMIN only (-20710).
   procedure set_active ( p_username varchar2, p_active number );

   -- ---------------------------------------------------------------------
   -- Administration (#8). Every procedure below requires an APEX session
   -- whose APP_USER holds the ADMIN role, both in the session (dynamic group
   -- enabled at sign-in) and in the tables (still active, still in an ADMIN
   -- group): -20710 otherwise, from SQLcl as well. None commits; on error,
   -- everything the call changed is rolled back.
   -- p_group_codes: group codes (ref_security_group.group_code) separated by
   -- ':', as a checkbox item returns them; null = no group.
   -- ---------------------------------------------------------------------

   -- Creates an active or inactive user with a password and groups. The name
   -- is trimmed and stored in upper case; -20711 if empty, -20712 if it
   -- exists (whatever the case), -20713 without a password, -20716 for an
   -- unknown group code.
   procedure create_user ( p_username     varchar2,
                           p_password     varchar2,
                           p_active       number,
                           p_group_codes  varchar2 );

   -- Saves the form of an existing user in one call: a new password when
   -- p_new_password is given (null = unchanged), the active flag, the
   -- groups. Turning an inactive user active without a new password is
   -- refused (-20714). -20715 if the result leaves no active administrator.
   procedure update_user ( p_username      varchar2,
                           p_new_password  varchar2,
                           p_active        number,
                           p_group_codes   varchar2 );

   -- Exactly these groups for the user, no more. -20716 for an unknown code,
   -- -20715 if it removes the last active administrator from ADMIN.
   procedure set_user_groups ( p_username varchar2, p_group_codes varchar2 );

   -- Name of the directory (AD) group of a group; trimmed, null or blank =
   -- unknown. The role of the group is never touched. -20716 for an unknown
   -- group, -20717 if another group already has this name (case-insensitive).
   procedure set_ad_group_name ( p_group_code varchar2, p_ad_group_name varchar2 );

end pkg_dbinv_security;
/
