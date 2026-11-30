# Banc d'essai `monitoring` / `chl_monitoring`

Ticket #19 (épopée #14). Le banc lance, contre **une** instance SQL Server, tous les checks
Zabbix et toutes les requêtes de collecte dbInventory avec deux comptes, et signale chaque
différence :

- **référence** : `monitoring` (sysadmin) ;
- **candidat** : `chl_monitoring` (droits minimaux).

Le banc est **en lecture seule** : il ne crée rien, ne modifie rien, et ne touche ni au compte
`monitoring` ni à Zabbix. Il ne remplace pas la création du compte (#15).

## Lancer

Depuis le serveur de collecte (là où se trouvent `sqlcmd` et `setup/inventory/`) :

```bash
export BENCH_REF_USER=monitoring     BENCH_REF_PASS='…'
export BENCH_CAND_USER=chl_monitoring BENCH_CAND_PASS='…'
setup/targets/mssql/bench_chl_monitoring.sh <hôte,port>
```

Les identifiants viennent **uniquement** de ces variables, jamais d'un argument du banc.
Saisir les mots de passe sans les laisser dans l'historique du shell (`read -rs BENCH_REF_PASS`).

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

Variables facultatives : `BENCH_OUT_DIR` (dossier des résultats, `./bench_results` par défaut, ignoré par git),
`BENCH_TIMEOUT` (secondes par check, 180).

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
