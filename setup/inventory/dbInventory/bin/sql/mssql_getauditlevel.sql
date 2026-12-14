-- AuditLevel de l'instance interrogee, lu dans sys.dm_server_registry (VIEW SERVER
-- STATE, pas de sysadmin). Valeur absente : la ligne reste NULL, comme avant, jamais
-- 'None' (0), qui voudrait dire "aucun audit" ; le scoring ne l'accepte pas.
SELECT
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),@@Servername),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+REPLACE(CASE WHEN A.AuditLevel = 0 THEN 'None'
   WHEN A.AuditLevel = 1 THEN 'Successful'
   WHEN A.AuditLevel = 2 THEN 'Failed'
   WHEN A.AuditLevel = 3 THEN 'All'
   END,'"','""')+'"'
FROM (SELECT (SELECT MAX(CONVERT(int,value_data)) FROM sys.dm_server_registry
   WHERE registry_key LIKE N'HKLM\Software\Microsoft\Microsoft SQL Server\MSSQL%\MSSQLServer'
     AND value_name = N'AuditLevel') AS AuditLevel) AS A
