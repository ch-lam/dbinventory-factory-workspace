# dbInventory — scripts de collecte, de chargement et de calcul

Ce dossier est déployé tel quel sur le serveur de collecte, sous `/inventory/dbInventory/`.

```
dbInventory/
├── .env            secrets et réglages, NON versionné (modèle : .env.example)
├── bin/            scripts
├── collect/        .lst du périmètre, CSV de la dernière collecte, archives <moteur>/<collect_id>/
└── data/           extraits réels de collecte conservés (voir data/README.md)
```

## Configuration : le `.env`

Aucun mot de passe n'est écrit dans les scripts. Ils sont lus dans `../.env` par
`bin/_dbinventory_env.sh` :

```bash
cp .env.example .env && chmod 600 .env    # puis renseigner les valeurs
```

Le `.gitignore` exclut tout `.env` : un script poussé depuis le serveur n'emporte
plus de secret avec lui.

| Variable | Rôle |
|---|---|
| `DBINVENTORY_{PROD,TEST}_{PASS,DSN}` | base dbInventory des loaders, du calcul et de `gen_collect_lists.sh` |
| `MONITORING_{ORACLE,MSSQL,POSTGRES}_PASS` | compte `monitoring` sur les cibles collectées |
| `DBINV_GEN_COLLECT_LISTS` | `1` : `get_info_all.sh` régénère les `.lst` depuis la base ; `0` (défaut) : `.lst` tenus à la main |

Variables d'exécution, hors `.env` :

- `DBINVENTORY_TARGET` (`prod` par défaut, ou `test`) choisit la base ;
- `DBINVENTORY_CONN_NAME` passe par une connexion SQLcl nommée à la place du `.env`. C'est la voie du poste de développement et de `fixtures/load_fixtures.sh` ;
- `DBINVENTORY_ARCHIVE=0` saute l'archive des CSV après chargement (et sa purge) ; le passage est enregistré au journal quand même ;
- `DBINVENTORY_ARCHIVE_DAYS` (30 par défaut) : âge au-delà duquel une archive est purgée ;
- `DBINVENTORY_SNAPSHOT_DATE` (`YYYY-MM-DD`, facultatif) : date du snapshot de `compute_info_all.sh`, le jour par défaut.

## Passages de collecte, journal et archives (#24)

Un **passage** est une exécution de `get_info_<moteur>_all.sh`. Il a un seul `collect_id`,
`COLL_ID_YYYYMMDD_HH24MISS`, fixé au départ et partagé par tous les collecteurs du moteur
(`bin/_collect_run.sh`, variable `DBINV_COLLECT_ID`). Un collecteur lancé seul génère le sien.
À la fin, `collect/<moteur>_collect_run.csv` donne les métadonnées du passage : `collect_id`,
moteur, début, fin, nombre de cibles du `.lst`, nombre de cibles en échec (d'après les
`error_db.lst` de chaque collecteur, cumulés dans `collect/<moteur>_run_errors.lst`).

`load_info_<moteur>.sh` charge ce CSV et enregistre le passage au journal `collect_run` par
`pkg_dbinv_collect_run` : il devient `LOADED`, le précédent `SUPERSEDED`. Sans ce CSV (archive
d'avant #24), le passage est enregistré avec le `collect_id` lu dans le staging. Puis il
archive les CSV du moteur dans `collect/<moteur>/<collect_id>/`, et supprime les archives de
plus de 30 jours, sauf celle du passage courant ; les anciens dossiers `collect/<yymmddHHMMSS>/`
suivent la même règle. `test/test_collect_run.sh` et le scénario 8 de
`test/test_get_info_mssql.sh` le vérifient sans base.

## Retirer une collecte incorrecte

Une collecte a tourné mais ses données sont fausses (une cible injoignable, un compte sans
ses droits, un CSV tronqué) : on la retire, et dbInventory revient sur le passage valide
précédent du même moteur. Les autres moteurs ne bougent pas.

```bash
cd bin
./rollback_collect.sh mssql --reason "sqlsrv-tst-01 injoignable pendant la collecte" --dry-run   # le plan
./rollback_collect.sh mssql --reason "sqlsrv-tst-01 injoignable pendant la collecte"             # demande confirmation
./rollback_collect.sh mssql COLL_ID_20261219_020000 --reason "…" --yes   # revenir sur un passage précis
```

| Option | Rôle |
|---|---|
| `<oracle\|mssql\|postgres>` | le moteur |
| `[collect_id]` | le passage à recharger, `SUPERSEDED` ; défaut : le dernier passage valide avant le courant |
| `--reason "<texte>"` | **obligatoire**, gardée au journal |
| `--by <qui>` | qui retire ; défaut : l'utilisateur OS |
| `--snapshot-date YYYY-MM-DD` | date du recalcul ; défaut : le jour |
| `--yes` | pas de confirmation |
| `--dry-run` | affiche le plan et s'arrête |

La base visée est celle des loaders : `DBINVENTORY_TARGET` (`prod`, ou `test`) avec le `.env`,
ou `DBINVENTORY_CONN_NAME`. Le script affiche d'abord son plan : moteur, passage retiré,
passage rechargé, archive, base visée. Puis, dans l'ordre de `pkg_dbinv_collect_run` :

1. il remplace les `collect/<moteur>_*.csv` par ceux de `collect/<moteur>/<collect_id>/`,
   et garde de côté ceux d'avant ;
2. il lance `DBINVENTORY_ARCHIVE=0 ./load_info_<moteur>.sh` : le passage rechargé redevient
   `LOADED`, le mauvais `SUPERSEDED` ;
3. il retire le mauvais passage (`retire_run` : `RETIRED`, avec qui, quand et pourquoi) et
   committe ;
4. il lance `compute_info_all.sh`, qui remplace les faits et les scores de la date (#23).

Il refuse, avec un code non nul et sans rien changer (ni `collect/`, ni le staging, ni le
journal), dans ces cas :

- sans raison ;
- sur un moteur inconnu ;
- quand le moteur n'a pas de passage courant, ou pas de passage valide antérieur ;
- quand le `collect_id` demandé est inconnu, `RETIRED` ou le passage courant ;
- quand l'archive manque (purgée après 30 jours), ou qu'elle contient un autre passage.

Les codes de sortie : 2 pour un appel incorrect, 3 pour un refus, 4 pour un abandon à la
confirmation, et 1 pour un échec en cours de route.

Si le **chargement** échoue, les CSV d'avant sont remis dans `collect/` et rien n'est retiré.
Le staging du moteur peut être vide, puisque le loader commence par `TRUNCATE` : le script
dit de relancer `DBINVENTORY_ARCHIVE=0 ./load_info_<moteur>.sh`, et de ne rien calculer avant.
Si le **calcul** échoue après le retrait, le journal est juste : il reste à relancer
`DBINVENTORY_SNAPSHOT_DATE=<date> ./compute_info_all.sh`. Un passage retiré ne se recharge
plus. `test/test_rollback_collect.sh` vérifie tout cela sans base.

Un loader lancé sur des CSV d'un passage retiré le refuse **avant** son `TRUNCATE`
(`bin/_collect_guard.sh`) : il calcule le `collect_id` des CSV comme le fera
`register_from_staging`, lit son statut au journal (`pkg_dbinv_collect_run.run_status`), et
sort en code 3 en disant quand, par qui et pourquoi le passage a été retiré. Rien n'est écrit :
ni le staging, ni le journal. Un journal illisible donne le code 1, sans rien écrire non plus.
`test/test_load_guard.sh` le vérifie sans base.

## Les deux entrées de la crontab

| Script | Fait |
|---|---|
| `bin/dbInventory_all.sh` | collecte, puis chargement, puis calcul, en **production** |
| `bin/dbInventory_load_test.sh` | recharge la même collecte dans la base de **test** et y recalcule les scores ; à planifier après le précédent |

Les deux sourcent `bin/_cron_env.sh`, qui apporte `ORACLE_HOME`, SQLcl et `sqlcmd`, car cron ne lit pas le `.profile`.

La règle d'arrêt est la même dans les deux :
- une collecte incomplète n'arrête pas la chaîne ;
- un chargement en échec, y compris des lignes rejetées, annule le calcul, et les scores de la veille restent en place.

Pour un lancement manuel d'une seule étape en test, il existe `load_info_{oracle,mssql,postgres}_test.sh` et `compute_info_all_test.sh`. Ce sont les scripts de production avec `DBINVENTORY_TARGET=test`.

## Transférer les données saisies (test → prod)

La collecte se recharge chaque nuit, mais ce qui est saisi dans l'application ne se recharge pas. Pour l'instant, cela concerne le registre applicatif. `export_ref_data.sh` et `import_ref_data.sh` font passer ces saisies d'une base à l'autre au moyen d'un fichier JSON. Le package `pkg_dbinv_transfer` (`pkg_dbinv_transfer`) doit être installé dans les deux bases.

```bash
cd bin
./export_ref_data.sh -t test -o /tmp/apps.json             # toutes les applications actives
./export_ref_data.sh -t test -a DPI,PACS -o /tmp/apps.json  # ou une sélection de codes
./import_ref_data.sh -t prod /tmp/apps.json                # SIMULATION : rapport, rien d'écrit
./import_ref_data.sh -t prod --apply /tmp/apps.json        # import réel
rm /tmp/apps.json
```

Règles :
- une application est reconnue par son **code**, jamais par son nom ni par un identifiant technique ;
- les rattachements sont transmis par leurs **noms** (plateforme, serveur, instance, base). Si l'élément existe dans la cible, il est rattaché ; sinon il est ignoré et listé dans le rapport ;
- ce que porte le fichier est créé ou mis à jour, et **rien n'est retiré** de la cible. Seules les lignes actives sont exportées ;
- **tout ou rien** : si une application est en erreur, rien n'est écrit ;
- réimporter le même fichier ne change plus rien. Le journal de chaque application note l'import, sa provenance et sa date.

Le fichier contient des noms, des adresses et les documents eux-mêmes. Supprimez-le après l'import, et ne le versionnez jamais.
