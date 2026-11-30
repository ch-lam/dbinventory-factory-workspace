# Compte de collecte MSSQL en moindre privilège (`chl_monitoring`)

`MSSQL_create_chl_monitoring.sql` crée, **à côté** de `monitoring`, un login `chl_monitoring` qui n'a
**aucun rôle** (ni serveur, ni base) et seulement des droits de lecture, pour dbInventory et Zabbix.
Il convient de SQL Server 2008 R2 SP1 à 2022, Express compris. L'ancien script
`MSSQL_create_monitoring_user.sql` (login `monitoring`, rôle `sysadmin`) n'est plus à utiliser : le
login `monitoring` n'est jamais modifié par le nouveau script.

## Paramètres

| Variable | Défaut | Rôle |
|---|---|---|
| `LoginName` | `chl_monitoring` | Login à créer. |
| `LoginPassword` | aucune valeur dans le fichier | Mot de passe, **utilisé seulement si le login n'existe pas** ; jamais changé sur un login existant. Pas d'apostrophe. À fournir même avec `Apply=0` (valeur factice). |
| `Apply` | `0` | `0` : n'exécute rien, affiche les commandes. `1` : exécute. `Apply=1` est refusé pour `LoginName=monitoring`. |

Le script affiche en tête les valeurs retenues : les lire avant de croire à une simulation.

## Lancer le script

**SSMS** : ouvrir le fichier, menu *Requête > Mode SQLCMD*. Les deux lignes `:setvar` du début
donnent `LoginName` et `Apply`. Ajouter **dans l'éditeur, sans enregistrer le fichier**, une ligne
`:setvar LoginPassword "…"` avant le premier lot. Exécuter.

**sqlcmd** : dans le script, `:setvar` l'emporte **toujours** sur `-v` (ordre du plus faible au plus
fort : variable d'environnement, `-v`, `:setvar`). Avec sqlcmd, `-v` ne change donc ni `Apply` ni
`LoginName` ; seul `LoginPassword`, qui n'a pas de `:setvar`, se passe de l'extérieur. Pour ne pas le
laisser dans l'historique du shell ni dans la liste des processus, le mettre dans une variable
d'environnement de la session (sqlcmd la lit), plutôt que dans `-v` :

```
set LoginPassword=<mot de passe>          (Windows ; Linux : export LoginPassword='<mot de passe>')
```

Pour changer `Apply` ou `LoginName`, modifier les deux lignes `:setvar` dans **une copie locale**
du fichier, qu'on ne commite jamais, puis lancer cette copie :

```
# 1. simulation (fichier tel quel : Apply 0, chl_monitoring) ; LoginPassword peut être factice
sqlcmd -S <instance> -E -b -i MSSQL_create_chl_monitoring.sql

# 2. application : copie locale avec ":setvar Apply 1"
sqlcmd -S <instance> -E -b -i chl_monitoring_apply.sql

# 3. comparaison avec l'ancien compte : copie locale avec ":setvar LoginName monitoring" (Apply reste 0)
sqlcmd -S <instance> -E -b -i chl_monitoring_compare.sql
```

Avec `-v Apply=1` sur le fichier tel quel, le script reste en simulation : l'en-tête affiche les valeurs
retenues, les lire. Une apostrophe dans le mot de passe donne une erreur de syntaxe : rien ne s'exécute.

Compte exécutant : `sysadmin`. Ne jamais écrire le mot de passe dans le fichier.

## Rejouable

Chaque ligne du plan est classée : `[à faire]`, `[déjà en place]` ou `[ignoré]` (avec la raison). Un
rejeu ne crée rien en double, n'élargit aucun droit, ne touche aucun mot de passe. Une base restaurée
ou attachée plus tard (2008 R2 et 2012) n'a pas l'utilisateur : relancer le script. L'état des lieux
final (version, login, rôles serveur, droits serveur, utilisateur/rôles/droits par base, `msdb`) est
affiché dans les deux modes ; avec `LoginName=monitoring`, `Apply=0`, il donne le point de
comparaison.

## Droits et justification

| Droit | Versions | Pourquoi |
|---|---|---|
| `VIEW SERVER STATE` | toutes | Lire les DMV d'instance (mémoire, sessions, I/O, performance). |
| `VIEW ANY DEFINITION` | toutes | Lire les métadonnées d'objets et les définitions (`sys.*`). |
| `VIEW ANY DATABASE` | toutes | Voir toutes les bases dans `sys.databases` (déjà donné à `public`, rendu explicite). |
| `ALTER TRACE` | toutes | Décision du responsable (2026-11-30) : les 7 modes de croissance et de réduction automatiques de `check_mssql_health.sh` lisent la trace par défaut. |
| `CONNECT ANY DATABASE` | ≥ 2014 (majeure 12) | Se connecter à toutes les bases, présentes et futures, sans utilisateur par base. Posé par SQL dynamique. |
| Utilisateur **sans rôle** dans chaque base en ligne et accessible en écriture, et dans `model` | 2008 R2 et 2012 | Remplace `CONNECT ANY DATABASE` : sans utilisateur, la sonde ne peut pas lire les métadonnées de la base. `model` fait hériter les bases créées ensuite. Les bases sautées (hors ligne, lecture seule, en restauration, secondaire AG, `tempdb`) sont listées avec leur raison. |
| `msdb` : un utilisateur, `SELECT` sur `dbo.backupset`, `dbo.backupmediafamily`, `dbo.sysjobs`, `dbo.sysjobhistory`, `dbo.sysjobsteps`, `dbo.sysjobschedules` | toutes | Âge des sauvegardes et état des jobs Agent. |
| `msdb` : `EXECUTE` sur `dbo.agent_datetime` | toutes | Convertir les dates et heures des jobs. |

Jamais posé : rôle fixe (serveur ou base, ni `db_datareader` ni `db_owner`), `GRANT EXECUTE` sur une
base entière, `WITH GRANT OPTION`, changement sur `public`, `guest`, `TRUSTWORTHY` ou le chaînage entre
bases.

## Marche à suivre sur la 2008 R2 de production

1. Lancer d'abord avec `Apply=0` : lire le plan (ce qui serait créé, les bases ignorées et pourquoi) et
   l'état des lieux. Aucune commande n'est exécutée.
2. Relancer avec `Apply=1` et le vrai mot de passe. Relire l'état des lieux : `est_membre` à 0 pour
   tous les rôles serveur, aucun rôle de base, les droits ci-dessus et seulement eux.
3. Changer les identifiants de collecte (dbInventory, Zabbix) pour `chl_monitoring`, et vérifier la
   collecte.
4. Une fois la collecte validée, le DBA désactive l'ancien compte, **hors du script** :
   `ALTER LOGIN [monitoring] DISABLE;`

## Risque restant

- `VIEW SERVER STATE` donne accès au **texte des requêtes en cours et en cache**
  (`sys.dm_exec_sql_text`, `sys.dm_exec_requests`), donc aux valeurs littérales qu'elles contiennent.
- `ALTER TRACE` permet de **créer une trace qui capte le texte des requêtes** de toutes les sessions.
- `VIEW ANY DEFINITION` expose le code des procédures et vues non chiffrées.

Le compte ne peut ni lire les tables de données ni modifier quoi que ce soit, mais ces trois droits
exposent des informations d'exploitation : le mot de passe de `chl_monitoring` se traite comme un
secret (coffre, pas de dépôt).
