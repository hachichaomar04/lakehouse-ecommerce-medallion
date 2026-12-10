# Journal des décisions de qualité des données

Chaque règle de la couche Silver est justifiée par un constat du data profiling
(`python 00_profiling.py` → `profiling_report.txt`).

## Constats majeurs du profiling

| Source | Constat | Volume |
|---|---|---|
| Clients.csv | Lignes `INCONNU` sans `client_id` | 10 |
| Clients.csv | `client_id` en double (60 lignes 100 % identiques) | 31 ids |
| Clients.csv | Seul vrai changement d'attribut : client 2 (London/UK → Paris/France). Client 1 : SFAX/TN = Sfax/Tunisia après standardisation | 1 client |
| Clients.csv | 11 variantes de pays, 16 de villes, segment vide ou avec espaces | — |
| Produits.csv | 100 produits (l'énoncé en annonce 108), aucun stock négatif | — |
| Produits.csv | 7 variantes de catégories, 8 de devises | — |
| Ventes.csv | Lignes vides (seul `vente_id` rempli) | 233 |
| Ventes.csv | Lignes en double exact | 100 |
| Ventes.csv | Date invalide `2023-13-45` | 250 |
| Ventes.csv | Montant = -10 avec quantité > 0 | 130 |
| Ventes.csv | Retours (quantité < 0), dont 6 avec montant négatif | 392 |
| Ventes.csv | Devise vide | 1 302 |
| Ventes.csv | Clients inconnus (501-520) | 321 |
| Ventes.csv | Produits inconnus (101-108) | 582 |
| Taux_change.csv | Complet du 2023-01-01 au 2024-12-30, aucun jour manquant | — |
| Ventes_stream.json | Propre, mais daté 2026 (aucun taux de change) | 200 |

## Décisions

| # | Sujet | Décision | Justification |
|---|---|---|---|
| Q1 | Lignes de ventes vides | Quarantaine, raison `LIGNE_VIDE` | Traçabilité : rien n'est supprimé sans trace |
| Q2 | Doublons | On garde la ligne la plus complète (`ROW_NUMBER()` ordonné par nb de colonnes remplies) | Ne perd pas d'information si les doublons diffèrent |
| Q3 | Devise vide | Pays du client : Tunisia → TND, France → EUR, sinon USD | Devise vide sur 16 % des ventes ; la devise du produit ne concorde que dans 27 % des cas |
| Q4 | Pays | `UK` → `United Kingdom`, `France` inchangé, + règles de l'énoncé | Pays absents de l'énoncé mais présents dans les données |
| Q5 | Villes | `UPPER(TRIM())` + table de correspondance (TUNISS→TUNIS, NY/NEW-YORK→NEW YORK, CASA→CASABLANCA) | Variantes découvertes au profiling |
| Q6 | Segment vide | `UNKNOWN` | 4 critères d'achat testés (CA, articles, nb d'achats, nb de produits) : 37-40 % d'exactitude, soit le niveau du hasard (36,4 %) et moins que « tout VIP » (47,5 %). Le segment n'est pas lié au comportement d'achat |
| Q7 | Clients `INCONNU` | Exclus de Silver, tracés dans `silver.quarantine_clients` | Aucune clé exploitable |
| Q8 | Clients / produits inconnus | Quarantaine (`CLIENT_INCONNU`, `PRODUIT_INCONNU`) | Conforme à l'énoncé |
| Q9 | Taux de quarantaine | Lignes en quarantaine / lignes brutes Bronze = **17,72 %** | Le seuil de 5 % n'est pas respecté (voir argumentaire) |
| Q10 | Ventes avec plusieurs défauts | Une ligne par vente, raisons concaténées (`A \| B`) | 1 ligne = 1 vente, le taux reste lisible |
| Q11 | Retour avec montant négatif | Valeur absolue du montant avant application du signe | 6 cas incohérents |
| Q12 | Signe des retours | Quantité et montant négatifs dans `fact_ventes` | `CA Total` = CA net des retours |
| Q13 | Stream daté 2026 | Année remplacée par 2024 dans `Ventes_stream.json` (original conservé) | Objectif : tester le micro-batch avec des taux disponibles |
| Q14 | Rechargement du stream | `_batch_id` par chargement + `INSERT … ON CONFLICT DO NOTHING` | Pipeline idempotent : relancer ne crée pas de doublons |
| Q15 | Dates SCD2 | Dates du CSV : client 2 London 2020-01-01 → 2024-06-01, puis Paris | `NOW()` rattacherait à tort toutes les ventes passées à l'ancienne ville |
| Q16 | Rattachement des faits | `fact_ventes` pointe vers la version du client valide à la date de la vente ; Power BI utilise la dimension SCD2 complète | Seule façon d'exploiter l'historique |
| Q17 | Accents dans les catégories | Normalisation `UPPER(TRIM())` + suppression des accents (`VÊTEMENTS` = `Vetements` → `VETEMENTS`) | La règle de l'énoncé seule laissait 2 catégories pour les vêtements |
| Q18 | Ramadan | Table de référence `data/ref/ramadan.csv` (dates officielles en Tunisie, 2026 prévisionnel) | Modifiable sans toucher au code |
| Q20 | Segment absent dans une version historique | Repris de la valeur connue du **même** client (client 2 : London `''` → `PREMIUM`). La procédure SCD2 corrige sur place une version de même date d'effet | Ce n'est pas l'imputation entre clients rejetée en Q6 : le segment du client est connu, seule la ligne ancienne est incomplète |
| Q21 | Clé primaire de la table de faits partitionnée | `PRIMARY KEY (vente_id, annee)` + colonne `annee` | PostgreSQL exige que la clé de partition fasse partie de la clé primaire |
| Q22 | Dimensions Gold | Mises à jour par UPSERT (clés stables) ; `fact_ventes` reconstruite depuis Silver à chaque exécution | Les relations Power BI ne cassent pas ; la table de faits reste toujours alignée sur Silver |
| Q23 | Relation clients dans Power BI | `fact_ventes` → `gold.dim_clients` (SCD2 complète). La vue `dim_clients_current` de l'énoncé est fournie pour les listes de clients actuels | Avec la vue courante seule, les 14 ventes du client 2 faites à Londres perdraient leur client (Q16) |
| Q24 | Mesure des performances | Table de faits dupliquée x150 (~1 M lignes) dans un schéma `bench` jetable | Sur 6 765 lignes, PostgreSQL préfère un parcours séquentiel et l'index ne montre rien |
| Q25 | Position du contrôle qualité | Entre Silver et Gold (`02b_quality_gate.sql`) | Un lot trop sale n'atteint jamais Power BI ; Silver garde la trace pour diagnostic |
| Q26 | Seuil de quarantaine | Paramètre du pipeline, 5 % par défaut (`run_pipeline.bat 20` pour un seuil justifié) | Démontrer l'échec à 5 % puis l'exécution avec un seuil argumenté |
| Q19 | Intervalle SCD2 | Validité `[date_debut, date_fin[`, version courante `date_fin = 9999-12-31` | Jointure simple par date, aucune vente sur deux versions |

## Résultats de 02_silver.sql (vérifiés)

| Indicateur | Valeur |
|---|---|
| Lignes Bronze (batch 8 100 + flux 200) | 8 300 |
| Doublons supprimés | 100 |
| Ventes en Silver (6 429 ventes + 336 retours) | 6 765 |
| Lignes en quarantaine | 1 435 |
| Taux de quarantaine (flux inclus) | **17,29 %** |
| Devises imputées selon le pays du client | 1 095 |
| SCD2 | 501 lignes pour 500 clients : client 2 London (2020-01-01 → 2024-06-01) puis Paris, segment PREMIUM sur les deux versions |
| Rejeu du script | Volumes identiques, aucune version SCD2 ajoutée, dates de premier rejet conservées |

## Argumentaire : quarantaine à 17,72 % au lieu de 5 %

| Raison | Lignes |
|---|---|
| PRODUIT_INCONNU | 572 |
| CLIENT_INCONNU | 318 |
| DATE_INVALIDE | 246 |
| LIGNE_VIDE | 230 |
| MONTANT_INVALIDE | 130 |

1. Le seuil remplit son rôle d'alarme : il signale un vrai problème de la source au lieu de le masquer.
2. 62 % des rejets viennent de référentiels incomplets (produits 101-108, clients 501-520), pas d'erreurs de traitement.
3. Chaque rejet est tracé avec sa raison, donc il peut être retraité quand les référentiels seront complétés.
4. Le seuil est paramétrable dans le pipeline (5 % par défaut) : on démontre l'échec à 5 %, puis l'exécution avec un seuil justifié.

## Version Databricks : décisions spécifiques

| # | Sujet | Décision | Justification |
|---|---|---|---|
| D1 | Création du catalogue | `CREATE CATALOG` en SQL | Sur Free Edition, la CLI `catalogs create` exige un emplacement de stockage ; le SQL utilise le stockage par défaut |
| D2 | Ingestion Bronze | Auto Loader (`STREAM read_files`), tout en STRING, schéma explicite pour le flux web | Le dossier du flux peut être vide au premier lancement ; un fichier n'est jamais relu (Q14) |
| D3 | Colonne `_batch_id` | Remplacée par l'update du pipeline (event log) + `_source_file` + `_file_modification_time` | Auto Loader trace nativement le fichier et le lot ; pas de compteur manuel |
| D4 | Silver | Materialized views recalculées | Q2, Q20 et la réévaluation de la quarantaine demandent une vision globale des données |
| D5 | SCD2 | Historique par fenêtres `LAG`/`LEAD`, clé `client_id * 100 + version` | La source est un instantané contenant l'historique, pas un flux de changements ; clé stable entre exécutions |
| D6 | Index et partitions | Liquid clustering `CLUSTER BY (annee, date_key, client_key)` | Delta n'a pas d'index ; le clustering fournit le data skipping |
| D7 | Contrôle qualité | Deux pipelines séparés par une tâche SQL `raise_error()` | Un échec d'expectation dans un même pipeline ne bloque pas les tables suivantes |
| D8 | Power BI | Dashboard AI/BI : mesures de dataset (CA Total, Panier Moyen, Taux Retour…), croissance et top 5 calculés en SQL (`LAG`, `RANK`) | Équivalent des mesures DAX, déployé par le bundle et rafraîchi par le job |
| D9 | Requêtes du dashboard en ASCII | Aucun accent dans les requêtes SQL du dashboard (le tiret « — » s'écrit `'—'`) ; un garde-fou dans `build_dashboard.py` refuse tout caractère non ASCII | Au déploiement, les caractères accentués des requêtes du dashboard étaient altérés (`—` devenait `â€”`), alors que les libellés restaient corrects. `chr(8212)` ne convient pas : Spark prend le code modulo 256 |
| D10 | Présentation du dashboard | Tri des barres par valeur décroissante, décembre 2024 signalé comme mois partiel (données jusqu'au 21/12), panier moyen au centime, « — » au lieu de `null`, nom sans préfixe `[dev]` | Relecture de l'export PDF : un mois incomplet ressemblait à une chute du CA et le top 10 était tronqué |
