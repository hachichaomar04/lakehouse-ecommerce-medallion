# Version Databricks : Lakehouse Medallion avec Lakeflow

Le même TP que la version PostgreSQL, reconstruit sur **Databricks** (Unity Catalog, Lakeflow
Declarative Pipelines, Lakeflow Jobs, dashboard AI/BI), entièrement décrit en code dans un
**Declarative Automation Bundle**. Les chiffres sont identiques à la version PostgreSQL au centime près.

## Architecture

```
 Volume landing/ ──Auto Loader──► BRONZE ──► SILVER ──► quality gate ──► GOLD ──► Dashboard AI/BI
  (CSV + JSON)     (streaming)     STRING     MV, SCD2     (tâche SQL)      étoile      (2 pages)
                                              quarantaine                   clustering
└──────────── pipeline tp2_bronze_silver ────────────┘                 └ pipeline tp2_gold ┘
└──────────────────────────────── job tp2_pipeline_job ────────────────────────────────────────┘
```

| Partie du TP (PostgreSQL) | Équivalent Databricks | Fichier |
|---|---|---|
| Base `vente_dw` + 3 schémas | Catalogue `tp2_vente_dw` + schémas `bronze` / `silver` / `gold` | `setup/00_setup.sql` |
| `\copy` des CSV, tables `*_raw` en TEXT | **Auto Loader** (`STREAM read_files`) vers des streaming tables, tout en STRING | `src/pipelines/bronze_silver/bronze/` |
| Micro-batch avec empreinte MD5 | Auto Loader ne lit **que les nouveaux fichiers** déposés dans `ventes_stream/` | `bronze/ventes_stream_raw.sql` |
| Nettoyage, quarantaine, raisons concaténées | Materialized views + **expectations** (métriques par règle dans l'onglet *Data quality*) | `silver/04_ventes.sql` |
| Procédure SCD2 | Historique calculé par fenêtres (`LAG` / `LEAD`), clés déterministes | `silver/02_clients.sql` |
| `dim_temps` + ramadan | Materialized view `sequence()` + table de référence | `silver/03_produits_taux_temps.sql` |
| Étoile, index, `PARTITION BY RANGE` | Materialized views Gold + **liquid clustering** `CLUSTER BY (annee, date_key, client_key)` | `src/pipelines/gold/star_schema.sql` |
| `run_pipeline.bat` + seuil 5 % | **Job** : pipeline → tâche SQL `raise_error()` → pipeline Gold → rafraîchissement du dashboard | `resources/tp2_pipeline.job.yml`, `src/sql/quality_gate.sql` |
| Power BI (mesures DAX, 2 pages) | **Dashboard AI/BI** : mesures de dataset, page Ventes, page Retours, filtres globaux | `src/dashboards/tp2_ventes.lvdash.json` |

## Choix propres à cette version

- **Deux pipelines au lieu d'un.** Dans un même pipeline, une règle de qualité en échec ne bloque pas
  les autres tables. Séparer Silver et Gold permet au job de bloquer la publication (Q25).
- **Silver en materialized views.** Le dédoublonnage « la ligne la plus complète gagne » (Q2), la reprise
  du segment connu du même client (Q20) et la réévaluation de la quarantaine demandent une vision de
  l'ensemble des données : des vues matérialisées recalculées par le moteur le font simplement et de façon
  rejouable. L'incrémental est porté par Bronze (Auto Loader).
- **Liquid clustering au lieu d'index et de partitions.** Delta n'a pas d'index B-tree ; le clustering
  range les fichiers selon `annee`, `date_key`, `client_key` pour que les filtres ignorent les fichiers
  inutiles (data skipping).
- **Clé SCD2 déterministe** `client_id * 100 + n° de version` : stable d'une exécution à l'autre, donc les
  liens de la table de faits ne changent pas.

## Résultats vérifiés (identiques à PostgreSQL)

| Indicateur | Valeur |
|---|---|
| Lignes Bronze (batch + flux) | 8 100 + 200 |
| Ventes Silver / Gold | 6 765 (6 565 batch + 200 web) |
| Quarantaine | 1 435 lignes, **17,29 %** |
| CA total | 16 133 227,82 TND |
| Panier moyen / taux de retour | 2 384,81 TND / 4,97 % |
| Croissance 2024 vs 2023 | -5,80 % |
| SCD2 client 2 | LONDON (14 ventes) puis PARIS (1 vente) |

## Exécution

Prérequis : Databricks CLI, un profil authentifié. Toutes les commandes depuis ce dossier `databricks/`.

```bash
# 1. Une seule fois : catalogue, schémas, volume (SQL editor ou CLI), puis dépôt des fichiers
databricks fs cp ../data/raw/Clients.csv     dbfs:/Volumes/tp2_vente_dw/bronze/landing/clients/
databricks fs cp ../data/raw/Produits.csv    dbfs:/Volumes/tp2_vente_dw/bronze/landing/produits/
databricks fs cp ../data/raw/Ventes.csv      dbfs:/Volumes/tp2_vente_dw/bronze/landing/ventes/
databricks fs cp ../data/raw/Taux_change.csv dbfs:/Volumes/tp2_vente_dw/bronze/landing/taux_change/
databricks fs cp ../data/ref/ramadan.csv     dbfs:/Volumes/tp2_vente_dw/bronze/landing/ref_ramadan/

# 2. Déploiement des pipelines, du job et du dashboard
databricks bundle validate --strict
databricks bundle deploy

# 3. Exécution : seuil de l'énoncé (échoue au contrôle qualité), puis seuil justifié
databricks bundle run tp2_pipeline_job
databricks bundle run tp2_pipeline_job --params seuil=20

# 4. Micro-batch : déposer un nouveau fichier de ventes web puis relancer le job
databricks fs cp ../data/stream/Ventes_stream_2024.json dbfs:/Volumes/tp2_vente_dw/bronze/landing/ventes_stream/
```
