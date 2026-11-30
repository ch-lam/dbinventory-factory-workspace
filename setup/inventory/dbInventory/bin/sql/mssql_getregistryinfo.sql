-- Valeurs du registre de l'instance interrogee, lues dans sys.dm_server_registry
-- (droit VIEW SERVER STATE, pas de sysadmin). La vue ne renvoie que les cles de
-- l'instance courante ; on filtre en plus sur le chemin complet de chaque valeur,
-- pour ne pas prendre une valeur homonyme (TcpPort d'une IP precise, par exemple).
-- Valeur absente : Hide Instance, ForceEncryption et TCP Port rendent '' (jamais 0,
-- qui voudrait dire "non cache" / "non force") ; NumErrorlogFiles rend -1.
SELECT
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),@@Servername),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+'Hide Instance'+'"'+','+
 '"'+REPLACE(ISNULL((SELECT MAX(CONVERT(varchar(20),value_data)) FROM sys.dm_server_registry
   WHERE registry_key LIKE N'HKLM\Software\Microsoft\Microsoft SQL Server\MSSQL%\MSSQLServer\SuperSocketNetLib'
     AND value_name = N'HideInstance'),'') COLLATE DATABASE_DEFAULT,'"','""')+'"';
GO
SELECT
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),@@Servername),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+'ForceEncryption'+'"'+','+
 '"'+REPLACE(ISNULL((SELECT MAX(CONVERT(varchar(20),value_data)) FROM sys.dm_server_registry
   WHERE registry_key LIKE N'HKLM\Software\Microsoft\Microsoft SQL Server\MSSQL%\MSSQLServer\SuperSocketNetLib'
     AND value_name = N'ForceEncryption'),'') COLLATE DATABASE_DEFAULT,'"','""')+'"';
GO
SELECT
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),@@Servername),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+'TCP Port'+'"'+','+
 '"'+REPLACE(ISNULL((SELECT MAX(CONVERT(varchar(256),value_data)) FROM sys.dm_server_registry
   WHERE registry_key LIKE N'HKLM\Software\Microsoft\Microsoft SQL Server\MSSQL%\MSSQLServer\SuperSocketNetLib\Tcp\IPAll'
     AND value_name = N'TcpPort'),'') COLLATE DATABASE_DEFAULT,'"','""')+'"';
GO
SELECT
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),@@Servername),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+'NumErrorlogFiles'+'"'+','+
 '"'+REPLACE(CONVERT(varchar(20),ISNULL((SELECT MAX(CONVERT(int,value_data)) FROM sys.dm_server_registry
   WHERE registry_key LIKE N'HKLM\Software\Microsoft\Microsoft SQL Server\MSSQL%\MSSQLServer'
     AND value_name = N'NumErrorLogs'), -1)),'"','""')+'"';
GO
