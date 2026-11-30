# Banc d'essai `monitoring` / `chl_monitoring`

Ticket #19 (épopée #14). Le banc lance, contre **une** instance SQL Server, tous les checks
Zabbix et toutes les requêtes de collecte dbInventory avec deux comptes, et signale chaque
différence :

- **référence** : `monitoring` (sysadmin) ;
- **candidat** : `chl_monitoring` (droits minimaux).

Le banc est **en lecture seule** : il ne crée rien, ne modifie rien, et ne touche ni au compte
`monitoring` ni à Zabbix. Il ne remplace pas la création du compte (#15).

## Prérequis

- **bash 4.2 ou plus** (`bash --version`).
- **Les deux comptes existent sur l'instance.** `monitoring` est l'existant ; `chl_monitoring` se
  crée avec le script de #15, `setup/targets/mssql/MSSQL_create_chl_monitoring.sql` (voir
  `setup/targets/mssql/README.md`, branche `integration/mssql-14`). Sans lui, **toutes** les lignes
  du candidat sont en écart : regarder d'abord la ligne `check_connect`. Si elle n'est pas `0:OK`
  des deux côtés, le reste du tableau ne dit rien sur les droits.
- **`sqlcmd`** : le banc ajoute `/opt/mssql-tools18/bin` en tête du `PATH` s'il existe (comme
  `check_mssql.sh`), puis cherche `sqlcmd`. Sinon il s'arrête (code 2) en disant où il a cherché.
- **Le plugin** `setup/inventory/dbMonitoring/bin/check_mssql_health.sh` (ConSol, Perl, autonome :
  les modules `Monitoring::GLPlugin` sont dans le fichier). Le banc le lance par `perl` s'il n'est
  pas exécutable. Ce que le code du plugin demande pour se connecter, selon `--method` :

  | `--method` | Ce qu'il faut |
  |---|---|
  | `dbi` (**défaut**) | les modules Perl **`DBI` et `DBD::Sybase`** (`DBI:Sybase:`), eux-mêmes bâtis sur **FreeTDS** (ou Sybase OCS) ; `--hostname` + `--port` (1433 par défaut), ou `--server <nom>` = une section de `freetds.conf` |
  | `sqsh` | l'exécutable **`sqsh`** dans le `PATH` (ou sous `$SQL_HOME`) ; sinon `UNKNOWN - sqsh command was not found` |
  | `sqlrelay` | le module Perl `DBD::SQLRelay`, et `--socket` |
  | `sqlcmd` | **inutilisable** : le code l'accepte comme valeur mais ne définit pas la classe correspondante |

  Sans `--method`, c'est donc `dbi` : si `DBD::Sybase` manque, chaque mode répond
  `CRITICAL - could not load perl module DBD::Sybase`, des deux côtés (aucun écart, mais rien
  n'est contrôlé). **Ce qui n'est pas vérifié ici** : lequel de ces moyens est installé sur le
  serveur de collecte, et avec quelle méthode Zabbix lance le plugin. À vérifier avant le banc :

  ```bash
  perl -MDBD::Sybase -e 'print "DBD::Sybase ok\n"'
  perl setup/inventory/dbMonitoring/bin/check_mssql_health.sh --hostname srv-test01 --port 1433 \
      --username monitoring --password '…' --mode connection-time
  ```

  Le second doit répondre `OK - … seconds to connect`. S'il échoue, reprendre les options du
  template Zabbix qui lance ce plugin (méthode, `--server`…) et les passer au banc par
  `BENCH_PLUGIN_OPTS` (ci-dessous). Le banc ne passe pas `--method` : il garde le défaut du plugin.
- **Variables facultatives du script** (toutes ont un défaut) :

  | Variable | Défaut | Rôle |
  |---|---|---|
  | `BENCH_PLUGIN` | `setup/inventory/dbMonitoring/bin/check_mssql_health.sh` | Le plugin à lancer. |
  | `BENCH_CHECK_MSSQL` | `setup/inventory/dbMonitoring/bin/check_mssql.sh` | Le script des 5 modes Zabbix. |
  | `BENCH_SQL_DIR` | `<BENCH_INFO_BIN_DIR>/sql` | Dossier des `mssql_*.sql`. |
  | `BENCH_INFO_BIN_DIR` | `setup/inventory/dbInventory/bin` | Dossier des `get_info_mssql*.sh` qui disent quelles requêtes lancer. |
  | `BENCH_OUT_DIR` | `./bench_results` | Dossier des résultats, relatif au dossier courant (ignoré par git). |
  | `BENCH_TIMEOUT` | `180` | Secondes accordées à chaque check. |
  | `BENCH_PLUGIN_OPTS` | vide | Options de connexion ajoutées à **chaque** appel du plugin, séparées par des espaces (ex. `"--method dbi --server MONSRV"`) ; sans guillemets internes. |
  | `BENCH_TOOLS_DIR` | `/opt/mssql-tools18/bin` | Dossier ajouté en tête du `PATH` pour `sqlcmd` s'il existe (surtout pour le test). |

## Lancer le banc

Depuis la **racine du dépôt**, sur le serveur de collecte (là où se trouvent `sqlcmd`, le plugin et
`setup/inventory/`). Chaque ligne se colle telle quelle ; remplacer `srv-test01,1433` par la cible.

`integration/mssql-14` réunit les tickets #15 à #19 de l'épopée #14 ; après la fusion des MR dans `main`, lancer le banc depuis `main`.

```bash
git fetch && git checkout integration/mssql-14
export PATH=/opt/mssql-tools18/bin:$PATH
export BENCH_REF_USER=monitoring BENCH_CAND_USER=chl_monitoring
read -rs BENCH_REF_PASS;  export BENCH_REF_PASS
read -rs BENCH_CAND_PASS; export BENCH_CAND_PASS
setup/targets/mssql/bench_chl_monitoring.sh srv-test01,1433
```

`read -rs` ne montre pas la saisie et ne la met pas dans l'historique : taper le mot de passe de
`monitoring`, Entrée, puis celui de `chl_monitoring`, Entrée. Le banc affiche une ligne par check,
puis `Résultats : ./bench_results/<AAAAMMJJ_HHMMSS>_<cible>` ; ce dossier (relatif au dossier
courant, donc à la racine du dépôt ici) contient `resultats.csv` et les sorties (voir Résultats).
Pour reprendre les options du template Zabbix, ajouter avant la dernière ligne, par exemple :
`export BENCH_PLUGIN_OPTS="--method dbi"`.

Les identifiants viennent **uniquement** de ces variables, jamais d'un argument du banc.

Pour chaque compte, le banc lance :

1. les 5 modes de `check_mssql.sh` (`check_connect`, `check_database_online`,
   `check_database_sqlexpress_space_used`, `check_database_diffbackup_age`,
   `check_backup_jobs_failed`), avec les seuils par défaut ;
2. les modes de surveillance de `check_mssql_health.sh` (liste dans le script ; exclus : `list-*`,
   `create-monitoring-user`, `delete-monitoring-user`, `encode`, `decode`, `sql`, `sql-runtime`,
   `aps-*`, voir le commentaire du script) ;
3. chaque `mssql_*.sql` appelé par `get_info_mssql*.sh`, par `sqlcmd -b -r1`. Un fichier qui écrit
   hors table temporaire (`#`) n'est pas lancé et ressort en écart (`REFUSE-ECRITURE` / `NON-LANCE`).

Le plugin reçoit `--statefilesdir` : un dossier d'état par compte, sous le dossier temporaire du banc
(supprimé à la fin). Le banc n'écrit donc jamais dans `/var/tmp/check_mssql_health`, l'état que
Zabbix utilise. Les modes à delta (cpu-busy, transactions, locks-*…) s'initialisent à chaque passe :
leur statut d'initialisation est le même des deux côtés, et c'est ce que compare le banc.

Code retour : **0** sans écart, **1** avec au moins un écart, **2** erreur d'usage (variable ou
argument manquant).

## Lire le tableau

Une ligne par check : type (`ZBX`, `HEALTH`, `SQL`), nom, résultat référence, résultat candidat,
`ÉCART` si les deux diffèrent. Sous une ligne en écart, le début des messages des deux comptes.

| Résultat | Sens |
|---|---|
| `0:OK`, `1:WARNING`, `2:CRITICAL`, `3:UNKNOWN` | code de sortie du check et son statut. `TIMEOUT` : dépassé le délai. |
| `+ERR` en suffixe | la sortie contient un marqueur d'erreur (permission, `Msg …, Level`, `Login failed`…). |
| `rc=0 lignes=12` | requête SQL : code retour de `sqlcmd` et nombre de lignes de données. |
| `… CONTENU` | même code et même nombre de lignes, mais le contenu trié des deux sorties diffère. |

**Limite des lignes `ZBX`** : `check_mssql.sh` lance `sqlcmd` sans `-b` ni `-r1`, donc un refus
(`Msg 229 …`) arrive sur la sortie standard et est avalé : `check_database_online`,
`check_database_diffbackup_age` et `check_backup_jobs_failed` répondent `0:OK` des deux côtés même
si un droit manque. Un `0:OK` des deux côtés sur ces trois modes **ne prouve pas le droit** ; ce sont
les lignes `SQL` (lancées avec `-b -r1`) et `check_connect` qui le prouvent.

Les seuils étant les mêmes pour les deux comptes, **seuls les statuts et les erreurs sont
comparés**, pas les valeurs mesurées. Lecture d'un écart :

- référence OK et candidat `UNKNOWN` / `+ERR` / `rc=1` : **un droit manque** à `chl_monitoring` ;
  le message dit lequel (`The SELECT permission was denied on …`) ;
- `rc=0` des deux côtés avec moins de lignes pour le candidat : la visibilité des métadonnées est
  tronquée (par exemple `VIEW ANY DEFINITION` ou les bases non accessibles) : c'est le piège le plus
  discret ;
- `CONTENU` : comparer `ref/<requête>.out` et `cand/<requête>.out`. Une donnée qui change d'une
  seconde à l'autre (date, compteur) peut donner un faux écart : relancer pour le confirmer.

## Résultats

`<BENCH_OUT_DIR>/<AAAAMMJJ_HHMMSS>_<cible>/` contient :

- `resultats.csv` (séparateur `;` : type, nom, référence, candidat, écart, détail) ;
- `ref/` et `cand/` : la sortie de chaque check (`.txt`) ; pour le SQL, les données triées (`.out`)
  et les erreurs (`.err`).

Le dossier est en droits `700` : il contient des données d'inventaire. Les mots de passe y sont
remplacés par `***`.

## Mots de passe

`check_mssql.sh` et le plugin reçoivent le mot de passe **en argument** (`-p`, `--password`), comme
quand Zabbix les lance : il est donc visible dans `ps` le temps du check, sur le serveur de
collecte. C'est accepté pour ce banc. `sqlcmd` le reçoit par `SQLCMDPASSWORD`. Le banc n'écrit un
mot de passe ni à l'écran, ni dans le CSV, ni dans le dossier de résultats, ni dans un journal
(masquage de toute sortie avant écriture).

## Campagne

Une instance à la fois, toujours **en lecture seule**, dans cet ordre :

1. instances de **test** d'abord : une par génération (2012 à 2022, Express comprise) ; corriger
   les droits de `chl_monitoring` (#15) tant qu'il reste des écarts, relancer ;
2. la **2008 R2 de production en dernier**, une fois toutes les autres sans écart : c'est la plus
   ancienne, donc la plus différente côté vues système et modèle de droits. Lancer hors des heures
   de pointe : les modes du plugin interrogent les compteurs et `msdb`.

Une instance est validée quand le banc rend **0** avec des sorties relues (un 0 n'est valable que
si les deux comptes se connectent : `check_connect` doit être `0:OK` des deux côtés). Garder le
dossier de résultats comme preuve. Après le ticket C (#17), relancer pour comparer les nouvelles
versions des requêtes.

## Test du banc

`setup/targets/mssql/test/run_bench_test.sh` lance le banc avec un faux `sqlcmd` et un faux plugin
(aucune base). Il vérifie : aucun écart quand les deux comptes reçoivent les mêmes réponses (code 0),
un écart signalé avec son message quand le candidat seul est refusé (mode Zabbix, mode du plugin,
requête SQL, contenu différent ; code 1), et l'absence de mot de passe dans toutes les sorties.
