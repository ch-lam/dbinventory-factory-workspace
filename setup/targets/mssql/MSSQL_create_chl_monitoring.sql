/*
** MSSQL_create_chl_monitoring.sql
**
** Cree, A COTE du login "monitoring", un login de collecte en moindre privilege
** (dbInventory et Zabbix) : aucun role serveur, aucun role de base, lecture seule.
** Compatible SQL Server 2008 R2 SP1 a 2022, Express compris. Mode d'emploi : README.md.
**
** A lancer en mode SQLCMD (SSMS : Requete > Mode SQLCMD) ou avec sqlcmd -v, par un DBA.
**
**   LoginName      login a creer (defaut chl_monitoring)
**   LoginPassword  mot de passe : AUCUNE valeur dans ce fichier. Il sert uniquement a creer un
**                  login absent ; le mot de passe d'un login existant n'est jamais change.
**                  Pas d'apostrophe dans la valeur. A donner meme avec Apply=0 (valeur factice).
**   Apply          0 (defaut) : n'execute RIEN, affiche les commandes ;
**                  1          : execute les commandes.
**
** Rejouable : ce qui est deja en place est indique et laisse tel quel ; rien n'est cree en
** double, rien n'est elargi, aucun mot de passe n'est modifie.
** Le login "monitoring" n'est jamais modifie (Apply=1 est refuse avec ce nom).
**
** Interdits : aucun role (serveur ou base), pas de GRANT EXECUTE sur une base entiere, pas de
** WITH GRANT OPTION, aucun changement sur public, guest, TRUSTWORTHY ou le chainage de bases.
**
** Structure : (1) le plan est calcule en lecture seule dans #plan ; (2) UN SEUL bloc, repere
** "POINT D'EXECUTION UNIQUE", teste Apply et execute ; (3) l'etat des lieux, en lecture seule.
** Les tables #plan et #rep sont des tables temporaires de la session, supprimees a la fin.
** Tout ce qui n'existe pas en 2008 R2 n'est qu'un texte dans une chaine (SQL dynamique).
*/

-- Valeurs par defaut. :setvar l'emporte TOUJOURS sur sqlcmd -v : avec sqlcmd, -v ne change ni
-- Apply ni LoginName. Pour Apply=1 ou un autre LoginName, modifier ces deux lignes dans une copie
-- locale, jamais commitee. LoginPassword, lui, n'est pas ici : -v ou variable d'environnement.
:setvar LoginName chl_monitoring
:setvar Apply 0
:on error exit

SET NOCOUNT ON;

DECLARE @login sysname, @pwd nvarchar(128), @apply bit, @major int;
DECLARE @sid varbinary(85), @login_exists bit;
DECLARE @p nvarchar(300), @q nvarchar(max);

IF N'$(Apply)' NOT IN (N'0', N'1')
BEGIN
    RAISERROR(N'Apply doit valoir 0 ou 1 (valeur recue : $(Apply)).', 16, 1);
    RETURN;
END;
SET @apply = CASE WHEN N'$(Apply)' = N'1' THEN 1 ELSE 0 END;
SET @login = N'$(LoginName)';
SET @pwd   = N'$(LoginPassword)';
SET @major = CAST(LEFT(CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)),
                       CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128))) - 1) AS int);

PRINT N'== chl_monitoring : LoginName=' + @login + N'  Apply=' + CAST(@apply AS nvarchar(1))
    + N'  version majeure=' + CAST(@major AS nvarchar(10))
    + CASE WHEN @apply = 0 THEN N'  (simulation : rien n''est execute)' ELSE N'  (EXECUTION)' END;

IF @login = N'monitoring' AND @apply = 1
BEGIN
    RAISERROR(N'Le login monitoring n''est jamais modifie par ce script : utiliser Apply=0.', 16, 1);
    RETURN;
END;
IF CHARINDEX(N'''', @pwd) > 0
BEGIN
    RAISERROR(N'LoginPassword ne doit pas contenir d''apostrophe.', 16, 1);
    RETURN;
END;

SELECT @sid = sid FROM sys.server_principals WHERE name = @login;
SET @login_exists = CASE WHEN @sid IS NULL THEN 0 ELSE 1 END;

IF @login_exists = 0 AND @apply = 1 AND LEN(@pwd) = 0
BEGIN
    RAISERROR(N'Le login n''existe pas : LoginPassword est obligatoire avec Apply=1.', 16, 1);
    RETURN;
END;

/* ------------------------------------------------------------------------------------------
** 1. Le plan (lecture seule). state : T = a faire, D = deja en place, S = ignore (reason).
** ---------------------------------------------------------------------------------------- */
IF OBJECT_ID(N'tempdb..#plan') IS NOT NULL DROP TABLE #plan;
IF OBJECT_ID(N'tempdb..#rep')  IS NOT NULL DROP TABLE #rep;
CREATE TABLE #plan (
    seq    int IDENTITY(1,1) PRIMARY KEY,
    db     sysname       NOT NULL,   -- base dans laquelle la commande s'execute (master pour le serveur)
    descr  nvarchar(400) NOT NULL,
    cmd    nvarchar(max) NULL,
    state  char(1)       NOT NULL,
    reason nvarchar(400) NULL
);
CREATE TABLE #rep (db sysname NULL, kind nvarchar(30) NOT NULL, detail nvarchar(400) NULL);

-- 1.1 Le login. Le mot de passe n'apparait jamais dans le plan : un jeton est remplace a l'execution.
IF @login_exists = 1
    INSERT #plan (db, descr, state) VALUES (N'master', N'login ' + QUOTENAME(@login), 'D');
ELSE
    INSERT #plan (db, descr, cmd, state)
    VALUES (N'master', N'creer le login ' + QUOTENAME(@login),
            N'CREATE LOGIN ' + QUOTENAME(@login) + N' WITH PASSWORD = N''<mot-de-passe>'', '
          + N'DEFAULT_DATABASE = [master], DEFAULT_LANGUAGE = [us_english], '
          + N'CHECK_EXPIRATION = OFF, CHECK_POLICY = ON', 'T');

-- 1.2 Les droits serveur. CONNECT ANY DATABASE n'existe qu'a partir de 2014 (version majeure 12).
DECLARE @srv TABLE (perm nvarchar(60) NOT NULL, minmajor int NOT NULL);
INSERT @srv (perm, minmajor) VALUES
    (N'VIEW SERVER STATE', 10), (N'VIEW ANY DEFINITION', 10), (N'VIEW ANY DATABASE', 10),
    (N'ALTER TRACE', 10), (N'CONNECT ANY DATABASE', 12);
DECLARE @perm nvarchar(60), @minmajor int, @n int;
DECLARE c_srv CURSOR LOCAL FAST_FORWARD FOR SELECT perm, minmajor FROM @srv;
OPEN c_srv;
FETCH NEXT FROM c_srv INTO @perm, @minmajor;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @major < @minmajor
        INSERT #plan (db, descr, state, reason)
        VALUES (N'master', N'droit serveur ' + @perm, 'S',
                N'n''existe pas avant 2014 : un utilisateur par base le remplace');
    ELSE
    BEGIN
        SELECT @n = COUNT(*)
          FROM sys.server_permissions sp
          JOIN sys.server_principals pr ON pr.principal_id = sp.grantee_principal_id
         WHERE pr.name = @login AND sp.class = 100 AND sp.permission_name = @perm
           AND sp.state IN ('G', 'W');
        IF @n > 0
            INSERT #plan (db, descr, state) VALUES (N'master', N'droit serveur ' + @perm, 'D');
        ELSE
            INSERT #plan (db, descr, cmd, state)
            VALUES (N'master', N'droit serveur ' + @perm,
                    N'GRANT ' + @perm + N' TO ' + QUOTENAME(@login), 'T');
    END;
    FETCH NEXT FROM c_srv INTO @perm, @minmajor;
END;
CLOSE c_srv; DEALLOCATE c_srv;

-- 1.3 Les utilisateurs de base : msdb (toutes versions) ; en 2008 R2 et 2012, aussi chaque base
-- en ligne et accessible en ecriture, model compris. Aucun role n'est donne.
DECLARE @msdb TABLE (perm nvarchar(20) NOT NULL, obj nvarchar(128) NOT NULL);
INSERT @msdb (perm, obj) VALUES
    (N'SELECT',  N'dbo.backupset'),      (N'SELECT',  N'dbo.backupmediafamily'),
    (N'SELECT',  N'dbo.sysjobs'),        (N'SELECT',  N'dbo.sysjobhistory'),
    (N'SELECT',  N'dbo.sysjobsteps'),    (N'SELECT',  N'dbo.sysjobschedules'),
    (N'EXECUTE', N'dbo.agent_datetime');

DECLARE @db sysname, @status nvarchar(60), @upd nvarchar(60), @reason nvarchar(400);
DECLARE @a int, @b int, @obj nvarchar(128), @user_ok bit;
DECLARE c_db CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.databases ORDER BY database_id;
OPEN c_db;
FETCH NEXT FROM c_db INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @db = N'msdb' OR (@major < 12 AND @db <> N'tempdb')
    BEGIN
        SET @status = CAST(DATABASEPROPERTYEX(@db, 'Status') AS nvarchar(60));
        SET @upd    = CAST(DATABASEPROPERTYEX(@db, 'Updateability') AS nvarchar(60));
        SET @reason = CASE
            WHEN ISNULL(@status, N'?') <> N'ONLINE' THEN N'base non en ligne (' + ISNULL(@status, N'?') + N')'
            WHEN ISNULL(@upd, N'?') <> N'READ_WRITE' THEN N'base en lecture seule ou secondaire AG (' + ISNULL(@upd, N'?') + N')'
            ELSE NULL END;
        SET @user_ok = 0;
        IF @reason IS NOT NULL
            INSERT #plan (db, descr, state, reason)
            VALUES (@db, N'utilisateur dans ' + QUOTENAME(@db), 'S', @reason);
        ELSE
        BEGIN TRY
            SET @p = QUOTENAME(@db) + N'.sys.sp_executesql';
            SET @q = N'SELECT @a = (SELECT COUNT(*) FROM sys.database_principals WHERE sid = @sid), '
                   + N'@b = (SELECT COUNT(*) FROM sys.database_principals WHERE name = @n '
                   + N'AND (sid <> @sid OR @sid IS NULL))';
            EXEC @p @q, N'@sid varbinary(85), @n sysname, @a int OUTPUT, @b int OUTPUT',
                 @sid = @sid, @n = @login, @a = @a OUTPUT, @b = @b OUTPUT;
            IF @a > 0
            BEGIN
                SET @user_ok = 1;
                INSERT #plan (db, descr, state) VALUES (@db, N'utilisateur dans ' + QUOTENAME(@db), 'D');
            END
            ELSE IF @b > 0
                INSERT #plan (db, descr, state, reason)
                VALUES (@db, N'utilisateur dans ' + QUOTENAME(@db), 'S',
                        N'un utilisateur de ce nom existe deja, lie a un autre login : a traiter par le DBA');
            ELSE
            BEGIN
                SET @user_ok = 1;
                INSERT #plan (db, descr, cmd, state)
                VALUES (@db, N'utilisateur dans ' + QUOTENAME(@db),
                        N'CREATE USER ' + QUOTENAME(@login) + N' FOR LOGIN ' + QUOTENAME(@login), 'T');
            END;
        END TRY
        BEGIN CATCH
            INSERT #plan (db, descr, state, reason)
            VALUES (@db, N'utilisateur dans ' + QUOTENAME(@db), 'S', N'erreur de lecture : ' + ERROR_MESSAGE());
        END CATCH;

        IF @db = N'msdb' AND @user_ok = 1
        BEGIN
            DECLARE c_m CURSOR LOCAL FAST_FORWARD FOR SELECT perm, obj FROM @msdb;
            OPEN c_m;
            FETCH NEXT FROM c_m INTO @perm, @obj;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                BEGIN TRY
                    SET @q = N'SELECT @a = CASE WHEN OBJECT_ID(@o) IS NULL THEN -1 ELSE (SELECT COUNT(*) '
                           + N'FROM sys.database_permissions p JOIN sys.database_principals u '
                           + N'ON u.principal_id = p.grantee_principal_id WHERE u.sid = @sid AND p.class = 1 '
                           + N'AND p.major_id = OBJECT_ID(@o) AND p.permission_name = @perm '
                           + N'AND p.state IN (''G'', ''W'')) END';
                    EXEC @p @q, N'@sid varbinary(85), @o nvarchar(128), @perm nvarchar(20), @a int OUTPUT',
                         @sid = @sid, @o = @obj, @perm = @perm, @a = @a OUTPUT;
                    IF @a = -1
                        INSERT #plan (db, descr, state, reason)
                        VALUES (N'msdb', @perm + N' sur msdb.' + @obj, 'S', N'objet absent de cette version');
                    ELSE IF @a > 0
                        INSERT #plan (db, descr, state) VALUES (N'msdb', @perm + N' sur msdb.' + @obj, 'D');
                    ELSE
                        INSERT #plan (db, descr, cmd, state)
                        VALUES (N'msdb', @perm + N' sur msdb.' + @obj,
                                N'GRANT ' + @perm + N' ON OBJECT::' + QUOTENAME(PARSENAME(@obj, 2)) + N'.'
                              + QUOTENAME(PARSENAME(@obj, 1)) + N' TO ' + QUOTENAME(@login), 'T');
                END TRY
                BEGIN CATCH
                    INSERT #plan (db, descr, state, reason)
                    VALUES (N'msdb', @perm + N' sur msdb.' + @obj, 'S', N'erreur de lecture : ' + ERROR_MESSAGE());
                END CATCH;
                FETCH NEXT FROM c_m INTO @perm, @obj;
            END;
            CLOSE c_m; DEALLOCATE c_m;
        END;
    END
    ELSE IF @db = N'tempdb' AND @major < 12
        INSERT #plan (db, descr, state, reason)
        VALUES (@db, N'utilisateur dans ' + QUOTENAME(@db), 'S', N'recreee a chaque demarrage');
    FETCH NEXT FROM c_db INTO @db;
END;
CLOSE c_db; DEALLOCATE c_db;

/* ------------------------------------------------------------------------------------------
** 2. POINT D'EXECUTION UNIQUE : seul endroit du script qui execute une modification.
**    Avec Apply = 0, la branche EXEC n'est jamais atteinte : les commandes sont seulement affichees.
** ---------------------------------------------------------------------------------------- */
DECLARE @seq int, @descr nvarchar(400), @cmd nvarchar(max), @state char(1), @why nvarchar(400);
DECLARE @failed bit, @todo int, @done int, @skipped int;
SET @failed = 0;
SELECT @todo = SUM(CASE WHEN state = 'T' THEN 1 ELSE 0 END),
       @done = SUM(CASE WHEN state = 'D' THEN 1 ELSE 0 END),
       @skipped = SUM(CASE WHEN state = 'S' THEN 1 ELSE 0 END)
  FROM #plan;
PRINT N'';
PRINT N'== Plan : ' + CAST(ISNULL(@todo, 0) AS nvarchar(10)) + N' a faire, '
    + CAST(ISNULL(@done, 0) AS nvarchar(10)) + N' deja en place, '
    + CAST(ISNULL(@skipped, 0) AS nvarchar(10)) + N' ignorees';

DECLARE c_plan CURSOR LOCAL FAST_FORWARD FOR
    SELECT seq, db, descr, cmd, state, reason FROM #plan ORDER BY seq;
OPEN c_plan;
FETCH NEXT FROM c_plan INTO @seq, @db, @descr, @cmd, @state, @why;
WHILE @@FETCH_STATUS = 0 AND @failed = 0
BEGIN
    IF @state = 'D'
        PRINT N'-- [deja en place] ' + @descr;
    ELSE IF @state = 'S'
        PRINT N'-- [ignore] ' + @descr + N' : ' + @why;
    ELSE IF @apply = 0
        PRINT N'-- [a faire, non execute] ' + @descr + NCHAR(13) + NCHAR(10)
            + N'USE ' + QUOTENAME(@db) + N'; ' + @cmd + N';';
    ELSE
    BEGIN
        PRINT N'-- [execution] ' + @descr;
        BEGIN TRY
            SET @p = QUOTENAME(@db) + N'.sys.sp_executesql';
            SET @cmd = REPLACE(@cmd, N'<mot-de-passe>', @pwd);
            EXEC @p @cmd;
        END TRY
        BEGIN CATCH
            SET @failed = 1;
            PRINT N'** ECHEC : ' + ERROR_MESSAGE();
        END CATCH;
    END;
    FETCH NEXT FROM c_plan INTO @seq, @db, @descr, @cmd, @state, @why;
END;
CLOSE c_plan; DEALLOCATE c_plan;
SET @pwd = NULL; SET @cmd = NULL;
IF @failed = 1
    RAISERROR(N'Execution interrompue sur une erreur : les commandes suivantes n''ont pas ete lancees. Relancer le script apres correction.', 16, 1);
ELSE IF @apply = 0
    PRINT N'== Simulation terminee : rien n''a ete execute. Relancer avec Apply=1 pour appliquer.';

/* ------------------------------------------------------------------------------------------
** 3. Etat des lieux (lecture seule), affiche dans les deux modes. Avec Apply=0 sur un login
**    a creer, il decrit l'etat AVANT. Utilisable tel quel avec LoginName=monitoring, Apply=0.
** ---------------------------------------------------------------------------------------- */
PRINT N'';
PRINT N'== Etat des lieux de ' + @login;

SELECT @@SERVERNAME AS server_name,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)) AS product_version,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition;

SELECT pr.name AS login_name, pr.type_desc, CASE pr.is_disabled WHEN 1 THEN N'desactive' ELSE N'actif' END AS etat,
       pr.default_database_name, sl.is_policy_checked, sl.is_expiration_checked
  FROM sys.server_principals pr
  LEFT JOIN sys.sql_logins sl ON sl.principal_id = pr.principal_id
 WHERE pr.name = @login;
IF @@ROWCOUNT = 0 PRINT N'Login absent.';

SELECT r.role_name, IS_SRVROLEMEMBER(r.role_name, @login) AS est_membre   -- NULL : login absent
  FROM (SELECT N'sysadmin' AS role_name UNION ALL SELECT N'securityadmin' UNION ALL SELECT N'serveradmin'
        UNION ALL SELECT N'setupadmin' UNION ALL SELECT N'processadmin' UNION ALL SELECT N'diskadmin'
        UNION ALL SELECT N'dbcreator' UNION ALL SELECT N'bulkadmin') r;

SELECT sp.class_desc, sp.permission_name, sp.state_desc
  FROM sys.server_permissions sp
  JOIN sys.server_principals pr ON pr.principal_id = sp.grantee_principal_id
 WHERE pr.name = @login
 ORDER BY sp.permission_name;

-- Par base : utilisateur, roles, droits explicites (msdb compris).
DECLARE c_rep CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM sys.databases ORDER BY database_id;
OPEN c_rep;
FETCH NEXT FROM c_rep INTO @db;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @status = CAST(DATABASEPROPERTYEX(@db, 'Status') AS nvarchar(60));
    IF ISNULL(@status, N'?') <> N'ONLINE'
        INSERT #rep (db, kind, detail) VALUES (@db, N'non lue', N'base non en ligne (' + ISNULL(@status, N'?') + N')');
    ELSE
    BEGIN TRY
        SET @p = QUOTENAME(@db) + N'.sys.sp_executesql';
        SET @q = N'DECLARE @uid int; '
          + N'SELECT @uid = principal_id FROM sys.database_principals WHERE sid = @sid; '
          + N'IF @uid IS NULL INSERT #rep (db, kind, detail) VALUES (DB_NAME(), N''utilisateur'', N''aucun''); '
          + N'ELSE BEGIN '
          + N'INSERT #rep (db, kind, detail) SELECT DB_NAME(), N''utilisateur'', name FROM sys.database_principals WHERE principal_id = @uid; '
          + N'INSERT #rep (db, kind, detail) SELECT DB_NAME(), N''role'', r.name FROM sys.database_role_members m '
          + N'JOIN sys.database_principals r ON r.principal_id = m.role_principal_id WHERE m.member_principal_id = @uid; '
          + N'INSERT #rep (db, kind, detail) SELECT DB_NAME(), N''droit'', p.state_desc + N'' '' + p.permission_name + N'' '' '
          + N'+ CASE p.class WHEN 0 THEN N''sur la base'' WHEN 1 THEN N''sur '' + ISNULL(OBJECT_SCHEMA_NAME(p.major_id) + N''.'' + OBJECT_NAME(p.major_id), N''?'') ELSE p.class_desc END '
          + N'FROM sys.database_permissions p WHERE p.grantee_principal_id = @uid; '
          + N'END';
        EXEC @p @q, N'@sid varbinary(85)', @sid = @sid;
    END TRY
    BEGIN CATCH
        INSERT #rep (db, kind, detail) VALUES (@db, N'non lue', ERROR_MESSAGE());
    END CATCH;
    FETCH NEXT FROM c_rep INTO @db;
END;
CLOSE c_rep; DEALLOCATE c_rep;

SELECT db AS base, kind AS nature, detail FROM #rep ORDER BY db, kind, detail;

DROP TABLE #rep;
DROP TABLE #plan;
GO
