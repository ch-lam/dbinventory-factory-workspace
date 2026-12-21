# Repository contract

This repository is the APEX workspace `DBINVENTORY`: every application of the workspace,
and the schema `DBINVENTORY` they share. The factory itself (services, DEV and DEMO, the
connections, the tools) is described by the `factory` skill; this file only says how the
repository works.

## Layout
- `workspace.yml`: the applications, their aliases, sources and ids. The pipeline reads only
  this file to know what to deploy.
- `apex/dbinventory/applications/<alias>/`: one APEXlang application per folder. The folder name
  IS the application alias: SQLcl's `apex export` and `apex import` rely on it.
- `database/dbinventory/`: the schema as `V__` migrations, `R__` code and `T__` checks,
  applied by `migrate.sh` (see its README).

## Rules
- Work on a branch, never on `main`. A change reaches DEV through a merge request merged by a
  human, then the pipeline.
- On every branch, the pipeline validates every application declared in `workspace.yml` and runs
  `migrate.sh --dry-run` against DEV.
- Only `main` deploys to DEV: it applies `database/dbinventory/` first, then imports the
  applications.
- A schema change is a new `V__` file, or an edit of an `R__` file. Never edit a `V__` file that
  has already been applied.
- Try every change on DEMO first:
  - `database/dbinventory/migrate.sh <DEMO connection>`;
  - then `apex validate` and `apex import` of the changed application.
- One application per folder, declared in `workspace.yml` with a fixed id outside 3000-8999. Its
  row goes in the table of `README.md`.
- No secret in the repository: connections are saved in SQLcl, and the pipeline's credentials
  are GitLab variables.

## Ce dépôt
- L'application `DBINVENTORY` a l'id 110, en DEV comme en DEMO.
- Schéma : les `V__` portent les tables et les données, les `R__` le code (packages, vues,
  triggers), un objet par fichier, dans l'ordre de `R__order.txt`. Corriger un package, c'est
  éditer son `R__`, jamais ajouter un `V__` qui le recopie.
- Les `T__` de `database/dbinventory/` ne contiennent que des contrôles indépendants des
  données (`T__000` objets invalides, `T__001` options payantes) ; les contrôles qui ont
  besoin des fixtures sont dans `fixtures/checks/`.
- **`X_000_reinstall_all.sql` et `X_001_cleanup_and_reinstall_all.sql` restent** : ils
  installent le schéma en une passe SQLcl dans un environnement temporaire (test, PDB
  jetable, poste du responsable), sans `migrate.sh`. Ils ne servent jamais sur DEV ou DEMO
  de la factory : `X_001` refuse un schéma qui porte `SCHEMA_MIGRATIONS`. Tout `V__`, `R__`
  ou `T__` ajouté va aussi dans `X_000`, dans l'ordre de `migrate.sh` ; `migrate.sh` (donc le
  pipeline, par `--dry-run`) échoue sinon. Ne pas les supprimer.
- Les fixtures se chargent en DEMO seulement (`fixtures/load_fixtures.sh`), jamais en DEV.
- Les envois de fichiers (pages 71 et 85) exigent `EXECUTE ON SYS.DBMS_CRYPTO` pour le schéma.
- Après chaque import, lancer `apex/dbinventory/bin/post_import.sh` : `apex validate` ne
  prouve pas que l'import a gardé le bloc `storage` des items de téléversement.

## Conventions du projet

Choix du responsable, repris du dépôt `dbinventory` :
- **Un inventaire, pas une supervision.** dbInventory suit la qualité et la conformité :
  sécurité, configuration, cycle de vie, capacité. Le temps réel et les alertes restent à
  Zabbix. Pas de contrôle de type « alerte ».
- **Ce que la norme CHL accepte se trace en conforme.** Un cas « accepté » donne une ligne
  `is_compliant = 1` qui nomme l'objet et dit pourquoi, jamais un filtre dans le `WHERE` : la
  ligne prouve que le point a été regardé. « Ne pas contrôler » est un filtre de périmètre. Dans
  le doute, demander lequel des deux.
- **Nommage du modèle** (`dim_`, `fact_`, `ref_`, `ext_`) :
  - PK : `<entité>_id`, contrainte `<entité>_pk` ;
  - UK : `<entité>_uk`, sur les vraies colonnes naturelles ;
  - FK : `<enfant>_<parent>_fk` ;
  - pas de `_sk` / `_bk` ;
  - les anciennes tables de référence en `pk_<table>` ne se renomment pas.
- **Staging** (chargé par `LOAD` SQLcl, de façon positionnelle) :
  - `collect_id` en première colonne, les colonnes à `DEFAULT` en fin de table ;
  - noms de moins de 30 caractères ;
  - un `TIMESTAMP` exige un `TIMESTAMP_FORMAT`.

  Une colonne déplacée ne lève aucune erreur : elle décale tout en silence.
- **APEX** :
  - pas de fil d'Ariane : une nouvelle page porte une région `page-title` en `staticContent` ;
  - le SQL d'un `.apx` garde des parenthèses équilibrées, sinon l'audit hors ligne perd le
    scope des régions ;
  - une colonne à retirer de l'écran passe en `type: hidden` et reste dans la requête (des
    liens et des rangs l'adressent) ;
  - des cases à cocher sur une LOV (valeurs séparées par `:`) sont un item
    `type: checkboxGroup` ; `type: checkbox` est la case unique, et refuse le bloc `lov` avec
    `Invalid property: type` puis `Invalid property: lov`.
- **SQLcl sur l'hôte de la factory** : ne pas exporter `JDK_JAVA_OPTIONS` (conseil du skill
  `apex-field-notes`) devant `sql`. La ligne `NOTE: Picked up JDK_JAVA_OPTIONS` casse le test de
  version du lanceur, qui répond « SQLcl requires Java 11 and above » sans rien lancer ;
  `apex validate` est propre sans elle.
- **Droits (RBAC, #7)** : la connexion se fait sur `ref_security_user` (`pkg_dbinv_security`).
  Les rôles `INFRA`, `DBA`, `RSSI`, `DPO`, `ADMIN` sont activés à la connexion comme groupes
  dynamiques ; un schéma d'autorisation les teste en `isInRoleOrGroup` avec
  `settings { type: custom }` et les codes de rôle, jamais un nom de personne ni une ACL APEX.
  Un rôle ajouté à un utilisateur ne compte qu'à sa connexion suivante. L'empreinte de
  `DBINVENTORY_ADMIN` est calculée par une copie de `hash_password` dans `V__007` :
  `fixtures/checks/T_006` prouve qu'elle concorde avec le package.
- **Une entrée de menu porte sa propre autorisation** : ne pas compter sur le schéma de la
  page cible pour la masquer. Toute entrée vers une page protégée porte le même
  `security { authorizationScheme }` (l'entrée Administration n'en avait pas avant #7).
- **Jeu de démo** : après tout changement de règle, lancer `fixtures/check_baseline.sh` et
  **lire le diff**. On ne recapture (`--capture`) qu'un écart expliqué.
- **Domaines de scoring libres** : `score_domain` (`fact_scoring`, `ref_scoring_weight`) n'a aucune contrainte ni table de référence ; un sixième domaine apparaît par simple ajout de données. Les cartes Compliance & Security de la page 1 ont cinq lignes fixes (Backup, Capacity, Licensing, Lifecycle, Security) ; tout domaine hors des cinq devient une ligne de plus, nommée, à la fin de la carte : ne pas les réduire aux cinq. Les quatre cartes de plateforme (Oracle, MS SQL, Postgres, MySQL) sont toujours affichées, même sans score ; une cinquième plateforme qui aurait des scores s'ajoute après.
- **Échappement dans un HTML Expression** : une substitution `#COL#` est échappée selon la
  colonne qu'elle nomme, pas selon la colonne qui porte l'expression. Une balise ouvrante
  construite en SQL dans une colonne `hidden` ressort donc en texte (`&lt;a …`), et un `title`
  déjà passé par `apex_escape.html_attribute` est échappé deux fois (`&amp;#x20;`). Soit le SQL
  rend le HTML complet d'une case, chaque valeur échappée une fois par `apex_escape`, avec
  `escapeSpecialChars: false` sur la colonne affichée ; soit il rend des valeurs brutes et le
  modèle les filtre (`#COL!ATTR#`, `#COL!RAW#`). Jamais une balise dans une colonne cachée.
- **Dashboard en contenu dynamique PL/SQL** : les régions `compliance` et `counters-band` de la
  page 1 sont de type `dynamicContent` (`source { plsqlFunctionBody: ```plsql … ``` }`), la
  fonction rend le HTML. Chaque valeur y est échappée une fois (`apex_escape.html` /
  `html_attribute`), les URL viennent de `apex_page.get_url`, et le CSS (`css/coverage.css`) ne
  vise que des classes `dbinv-*` et nos variables. Pour la tester sans session APEX, envelopper le
  corps dans une fonction locale et afficher le CLOB par `dbms_output` ; `apex_page.get_url` rend
  alors `f?p=:21::::21:P21_DOMAIN:Backup`, sans session ni somme de contrôle.
- **Palette commune** : les variables `--dbinv-*` (statuts adoucis, gris, piste, fonds, texte,
  accents des plateformes, `--dbinv-derog` pour DEROGATED) vivent une seule fois, sur `:root`,
  dans `css/dbinv-palette.css`. La page 1 (avec `coverage.css`) et les pages 25/26, 35/36, 45/46
  (avec `nis2.css`) le chargent **avant** leur CSS propre, dans `css { fileUrls: [ … ] }`. Une
  page qui utilise la palette sans charger ce fichier perd toutes ses couleurs en silence. Pas de
  copie des variables dans un autre fichier ; une couleur nouvelle s'ajoute là.
- **Bande Posture NIS2** : six requêtes `*-nis2` identiques au type d'entité et à l'item près ;
  en changer une, c'est changer les six. La région prend le modèle sans habillage
  `@/blank-with-attributes` (aucune bordure, ombre ni marge de modèle) ; le panneau (`--dbinv-panel`,
  coins de 10 px, marge basse de 16 px comme les autres régions) est dessiné par `.nis2-band` dans `css/nis2.css`, sans
  classe interne d'APEX. Ni titre de bande ni ligne secondaire : une tuile = chiffre + titre du
  domaine. Le balisage est complet dans une seule colonne
  (`escapeSpecialChars: false`) ; le séparateur de l'info-bulle est écrit `&#183;` (jamais `chr(183)`, invalide
  en AL32UTF8). Tester une de ces requêtes sous SQLcl : `set define '~'`, sinon `&#183;` y est
  pris pour une substitution.
- **Graphiques de la page 1 en panneaux doux** : les six régions de graphique portent
  `cssClasses: dbinv-chart-panel`, les options de modèle `t-Region--noBorder` et
  `chartLayout { height: 240 }` ; le CSS est à la fin de `css/coverage.css`. Il vise, sous notre
  classe, quatre classes internes d'Universal Theme : `.t-Region` (fond, coins, sans bordure ni
  ombre), `.t-Region-header` (bandeau transparent), `.t-Region-title` (petit titre en capitales
  grises, repris de `.dbinv-kgh`) et `.t-Region-body` (marges). Le modèle `@/standard` n'offre
  pas ce style par option. **À revoir à chaque montée de version d'APEX** : si elles changent, les
  panneaux reviennent au style du thème sans erreur.
- **Mode de chiffrement réseau Oracle mesuré (#21)** : `oracle_sec_net_enc_audit` porte, en plus des
  lignes `AUDIT` et `CLIENT`, une ligne `MODE` par base primaire : `pdb_name` = `NON CONTAINER` ou
  `CDB`, **le mode dans la colonne `username`** (`REQUIRED`, `NOT_REQUIRED`, `UNKNOWN`), les autres
  colonnes vides. Elle vient d'une seconde connexion avec un `sqlnet.ora` dédié en
  `SQLNET.ENCRYPTION_CLIENT = REJECTED` (`net_mode_probe`, `get_info_oracle_common.sh`) : `ORA-12660` =
  `REQUIRED`, succès = `NOT_REQUIRED`, autre erreur = `UNKNOWN` (consignée). La mesure prime sur la
  table d'audit ; `UNKNOWN` ou absence de ligne = non mesuré, règle d'avant. Une base `NOT_REQUIRED` sans
  table échoue `ORACLE_NETWORK_UNENCRYPTED_CLIENT` (ligne `*`). Test : `setup/inventory/dbInventory/test/net_mode_probe_test.sh`.
- **L'ETL remplace le snapshot de sa date (#23)** : `pkg_dbinv_inventory.load_facts` et chaque étape
  de `pkg_dbinv_scoring` (`load_findings`, `load_compliance`, `load_scoring`) suppriment les lignes de
  `p_snapshot_date` de la table qu'ils écrivent avant de la recharger ; seul `load_all` committe, un échec
  rend l'ancien snapshot. Les autres dates ne sont jamais touchées. `load_findings` seul laisse la date sans
  dérogations : toujours le faire suivre de `apply_exceptions`.
- **collect_id par passage et journal des passages (#24)** : un passage = une exécution de
  `get_info_<moteur>_all.sh`, un seul `collect_id` **`COLL_ID_YYYYMMDD_HH24MISS`** (23 car.,
  colonnes à 32 depuis `V__011`), fixé par `_collect_run.sh` et exporté en `DBINV_COLLECT_ID` ;
  `get_info_<moteur>_common.sh` n'en génère un que lancé seul. Fin de passage :
  `collect/<moteur>_collect_run.csv` (`collect_id`, moteur, début, fin, cibles, cibles en échec),
  chargé dans `<moteur>_collect_run`. Le journal `collect_run` (un `LOADED` au plus par moteur,
  `SUPERSEDED`, `RETIRED`) ne s'écrit que par `pkg_dbinv_collect_run`, qui ne committe pas :
  `register_run` / `register_from_staging` (appelé par chaque loader avant son `COMMIT` ; rejouer
  un `collect_id` le remet `LOADED` sans doublon, un `RETIRED` est refusé), `retire_run` (raison
  obligatoire, refuse le `LOADED` et le seul passage valide : recharger d'abord le remplaçant),
  `current_run`, `previous_valid_run`, `collect_id_time`. `v_entity_collect_date` lit les deux
  formats (date = `substr(9, 8)`). Archives : `collect/<moteur>/<collect_id>/` ; à chaque
  chargement archivé, purge des dossiers de plus de 30 jours (date de modification) du moteur,
  sauf celui du passage courant, et des anciens `collect/<yymmddHHMMSS>/`
  (`_collect_archive.sh`). `DBINVENTORY_ARCHIVE=0` : ni archive ni purge, passage enregistré
  quand même. Un loader exige `V__011` et le package dans la base visée (prod **et** test).
  Retour arrière : `bin/rollback_collect.sh <moteur> [collect_id] --reason …` (recopie l'archive
  du moteur seul dans `collect/`, `DBINVENTORY_ARCHIVE=0` loader, `retire_run`, puis
  `compute_info_all.sh` à `--snapshot-date`, passée par `DBINVENTORY_SNAPSHOT_DATE`) ; tout refus
  sort avant d'écrire, un chargement en échec remet les CSV d'avant ; `test/test_rollback_collect.sh`.
  Un loader refuse un passage RETIRED avant le TRUNCATE (`_collect_guard.sh`, lecture par
  `run_status`, code 3, rien d'écrit) et envoie le mail d'erreur du loader (`send_error_mail`,
  défini avant le garde-fou ; journal illisible, code 1 : même chose) ; le TRUNCATE valide le staging même si la suite échoue, donc
  le -20803 de `register_run` seul laisserait le staging vide. `test/test_load_guard.sh`.
  Second passage du jeu : `fixtures/load_fixtures.sh --second-run mssql|postgres`.
- **MR empilées** : une MR dont la base vient d'être mergée se re-cible sur `main`, sinon elle
  se merge dans une branche morte. C'est arrivé à la PR #42 de `dbinventory`.
- **Collecte sécurité Oracle : droits de `MONITORING` (non-CDB) et de `C##MONITORING` (CDB)** :
  `MONITORING` n'a que `SELECT_CATALOG_ROLE`, qui ne couvre ni `SYS.DBA_USERS_WITH_DEFPWD` ni
  `SYS.AUDIT_UNIFIED_ENABLED_POLICIES` : `ORA-00942` sur une non-CDB. `C##MONITORING` a
  `SELECT ANY DICTIONARY` et passe, ce qui masque le défaut en CDB. Les droits se posent par
  `GRANT SELECT` ciblés (`ORACLE_create_monitoring_user.sql`, et `ORACLE_grant_monitoring_security_views.sql`
  en SYS sur une base existante), jamais par `SELECT ANY DICTIONARY` ni `AUDIT_VIEWER`.
  `get_info_oracle_security.sh` sonde chaque lecture (`read_ok`, SQL dynamique qui intercepte
  -942/-1031) et écrit « droit manquant sur <objet> — GRANT … » dans `error_db.lst` au lieu de
  laisser passer un `ORA-`. Une vérification par `ALL_VIEWS` n'est pas fiable sous
  `SELECT ANY DICTIONARY`. Un bloc de sonde ne doit jamais imprimer `SQLERRM` : `sql_run` relève
  tout `ORA-` en début de ligne.

- **Collecte MSSQL sans `sysadmin` (#17)** : le registre se lit par `sys.dm_server_registry` (filtre sur le
  chemin complet `...\\MSSQL%\\MSSQLServer[\\SuperSocketNetLib[\\Tcp\\IPAll]]`, jamais sur le seul `value_name`)
  et le compte de service par `sys.dm_server_services` (ligne `sqlservr.exe`, pas l'Agent) ; plus de
  `xp_instance_regread`. Une valeur absente reste vide (`NumErrorlogFiles` : `-1`, `AuditLevel` : NULL), jamais `0`,
  qui voudrait dire « non caché » ou « aucun audit » pour le scoring. `sp_validatelogins` n'est plus appelé :
  `mssql_validatelogin.csv` est produit vide.

- **Collecte MSSQL : erreurs de `sqlcmd` (#16)** : `sqlcmd_run` passe `-b -r1` et le mot de passe par
  `SQLCMDPASSWORD` (jamais `-P`, jamais `set -x`) ; le stderr va dans `bin/logs/get_info_mssql*_<date>.log`.
  Un `grep -v` dans un tuyau rend 1 quand rien ne passe (sortie vide) : avec `set -o pipefail`, c'est une
  fausse erreur. Utiliser `drop_lines` (get_info_mssql_common.sh), pas `grep -v`. Un `.sql` ne doit pas
  pouvoir lever d'erreur « normale » (version ancienne) : avec `-b` elle devient une alerte ; tester la
  version dans la requête. `setup/inventory/dbInventory/test/test_get_info_mssql.sh` (faux `sqlcmd`, sans
  SQL Server) le prouve ; `--capture` ne refait les CSV de référence qu'avec un format changé volontairement.

## Outillage portable Windows et Linux : ne pas le réduire à Linux

`database/dbinventory/migrate.sh`, `apex/dbinventory/bin/*.sh`, `fixtures/*.sh` et
`fixtures/sqlcl.sh` doivent tourner **sur l'hôte Linux de la factory et sous Git Bash
Windows** (poste du responsable : environnements temporaires, tests). C'est un choix du
responsable, pas un reste à nettoyer.

Ne pas retirer, même si Linux n'en a pas besoin :
- la conversion de chemins `to_win` / `cygpath -m` (sans cygpath, elle ne fait rien) ;
- `java.exe` et `C:/Program Files/Java` dans la recherche du JDK ;
- le stdin de SQLcl depuis un vrai fichier vide, jamais un pipe, un heredoc ou `/dev/null` ;
- `-Dorg.jline.terminal.provider=dumb` dans `JAVA_TOOL_OPTIONS` ;
- `MSYS_NO_PATHCONV=1` devant un appel à SQLcl qui passe un argument commençant par `/`
  (`/nolog`) : MSYS le réécrit sinon en `C:/Program Files/Git/nolog`.

Sans eux, SQLcl sous Windows écrit `java.io.IOException` à la place du résultat et **rend
0** : un script qui n'a rien fait annonce un succès. `migrate.sh` compte en plus une
`IOException` comme un échec, et calcule ses sommes de contrôle sans les retours chariot,
pour qu'un checkout CRLF et un checkout LF donnent la même. Une évolution de l'outillage
se teste sur les deux. Réduire à un seul système demande une validation écrite du
responsable.

## Options et packs Oracle payants : interdits sans validation explicite

Aucune option ni aucun pack Oracle soumis à licence ne doit être utilisé, que ce soit dans
le schéma dbInventory, dans les scripts de collecte ou de supervision, ou dans un script
posé sur une base cible, **sans une validation claire et écrite du responsable des
licences**. Une suggestion, une habitude ou « c'est disponible sur la base » ne valent
pas validation.

Oracle ne refuse pas une option non licenciée : il l'exécute et **enregistre l'usage**
(`DBA_FEATURE_USAGE_STATISTICS`), que l'audit LMS lira. Une vue lisible ou une clause
acceptée n'est pas une licence. Le parc compte des Standard Edition 2, où aucune de ces
options n'est licenciable.

Exemples, liste non exhaustive :

| Option / pack | Ce qui la déclenche |
|---|---|
| Advanced Compression | `COMPRESS` / `DEDUPLICATE` sur un LOB SecureFile, `ROW STORE COMPRESS ADVANCED`, `COMPRESS ADVANCED` sur un index, compression RMAN LOW/MEDIUM/HIGH, Data Pump `COMPRESSION=ALL` ou `DATA_ONLY` |
| Diagnostics / Tuning Pack | `DBA_HIST_*`, `V$ACTIVE_SESSION_HISTORY`, `V$SQL_MONITOR`, rapports AWR/ASH/ADDM, SQL Tuning Advisor, profils SQL |
| Partitioning | `PARTITION BY RANGE/LIST/HASH` sur une table ou un index |
| Advanced Security | TDE (colonne ou tablespace), `ENCRYPT` sur un LOB, Data Redaction |
| Database In-Memory | `INMEMORY` |
| Autres options EE | Active Data Guard, RAC, Database Vault, Label Security, OLAP, Real Application Testing, Multitenant au-delà de 3 PDB |

Et en SE2, rien de ce qui est réservé à l'Enterprise Edition : compression de base,
`ALTER TABLE ... MOVE ONLINE`, parallélisme, index bitmap, etc.

**Conduite à tenir** : en cas de doute sur une clause, une vue ou un paramètre, s'arrêter
et demander avant de l'écrire. Pour une requête de collecte qui doit lire une vue
d'un pack, passer par `fct_has_diag_pack` (voir `setup/inventory/dbMonitoring/bin/check_oracle.sh`).

**Garde-fou** : `database/dbinventory/T__001_no_licensed_options.sql`, lancé par
`migrate.sh` et par `X_000`, échoue si le schéma utilise une de ces options. Une option validée se traduit par une
modification de ce test, jamais par son contournement.

Historique : en 2026-11, deux LOB de documents (`ref_exception_document`,
`ref_application_document`) avaient été créés en `securefile ( compress )` (Advanced
Compression). Les bases concernées ont dû être reconstruites pour effacer la trace
d'utilisation.
