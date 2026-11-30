/*
** ANCIEN COMPTE. Ce script cree le login "monitoring" dans le role sysadmin : il est appele a etre
** desactive. Le compte de remplacement, en moindre privilege (aucun role, lecture seule), est cree
** par MSSQL_create_chl_monitoring.sql (mode d'emploi : README.md). Ce fichier n'est plus a utiliser
** pour une nouvelle instance.
*/

/*
** Create Monitoring user for Zabbix collector to be deployed in all mssql servers
** (it should be part of post deployment template after a new cdb/pdb, this script if for 
**  manual deployment only and documentation purposes).
*/

USE [master]
GO
CREATE LOGIN [monitoring] WITH PASSWORD='***************************', DEFAULT_DATABASE=[master], DEFAULT_LANGUAGE=[us_english], CHECK_EXPIRATION=OFF, CHECK_POLICY=ON
GO
ALTER SERVER ROLE [sysadmin] ADD MEMBER [monitoring]
GO