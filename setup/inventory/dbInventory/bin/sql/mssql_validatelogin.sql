-- N'est plus appele par get_info_mssql.sh (ticket #17).
-- sp_validatelogins exige sysadmin ou securityadmin, ce que le compte de collecte en
-- moindre privilege (#14) n'a pas, et ses donnees (mssql_validatelogin) ne servent a
-- aucune regle. get_info_mssql.sh produit toujours un mssql_validatelogin.csv VIDE,
-- pour que load_info_mssql.sh et le jeu de demo ne changent pas. La future regle
-- "logins Windows orphelins" aura son propre mecanisme privilegie, qui reprendra ce script.
 IF (OBJECT_ID('tempdb..#invalidlogins') IS NOT NULL)
BEGIN
DROP TABLE #invalidlogins
END
CREATE TABLE #invalidlogins(
ACCTSID VARBINARY(85)
, NTLOGIN SYSNAME)
INSERT INTO #invalidlogins
EXEC sys.sp_validatelogins
SELECT
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),@@servername),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+REPLACE(ISNULL(CONVERT(varchar(85),IL.ACCTSID,1),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+REPLACE(ISNULL(CONVERT(varchar(128),IL.NTLogin),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+REPLACE(ISNULL(CONVERT(varchar(10),SP.is_disabled),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+REPLACE(ISNULL(CONVERT(varchar(19),SP.modify_date,120),'') COLLATE DATABASE_DEFAULT,'"','""')+'"'+','+
 '"'+REPLACE(CONVERT(varchar(19),getdate(),120),'"','""')+'"'
FROM #invalidlogins as IL
join sys.server_principals as SP on IL.NTLOGIN = SP.Name
order by IL.NTLogin
