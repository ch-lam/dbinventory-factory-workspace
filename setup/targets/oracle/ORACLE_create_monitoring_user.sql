/*
** Create MONITORING user for Zabbix collector to be deployed in all oracle databases
** (it should be part of post deployment template after a new cdb/pdb, this script if for 
**  manual deployment only and documentation purposes).
*/
-- create monitoring profile to avoid password lock
create profile MONITORING limit PASSWORD_LIFE_TIME UNLIMITED;

-- Create user and privs.
create user MONITORING identified by "*******************************" -- use secret server to retreive correct value.
       profile MONITORING;
grant create session to MONITORING;
grant SELECT_CATALOG_ROLE to MONITORING;

-- SELECT_CATALOG_ROLE ne couvre pas ces deux vues SYS : sans ces GRANT, la collecte
-- de securite tombe en ORA-00942 sur une base non-CDB (C##MONITORING, lui, a
-- SELECT ANY DICTIONARY). Droits cibles : ni SELECT ANY DICTIONARY ni AUDIT_VIEWER.
grant select on SYS.DBA_USERS_WITH_DEFPWD to MONITORING;
-- AUDIT_UNIFIED_ENABLED_POLICIES : Unified Auditing, 12.1 et plus (absente en 11g).
grant select on SYS.AUDIT_UNIFIED_ENABLED_POLICIES to MONITORING;

-- create view as X$ cannot be granted directly, then grant select on view
create view vw_x$dbgalertext as select * from sys.x$dbgalertext;
grant select on vw_x$dbgalertext to MONITORING;

-- In case MONITORING user password expired (prior to profile creation)
create profile MONITORING limit PASSWORD_LIFE_TIME UNLIMITED;
alter user MONITORING profile MONITORING;
alter user MONITORING identified by "*******************************" account unlock;

