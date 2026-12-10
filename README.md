# Lakehouse BI e-commerce : PostgreSQL (Medallion) + Power BI

Entrepôt de données construit en architecture **Medallion (Bronze → Silver → Gold)** sur PostgreSQL 18,
à partir de données e-commerce volontairement sales, puis exploité dans un dashboard Power BI.

**Question métier :** comment construire un entrepôt fiable qui ne casse pas quand un client change
de pays et quand une nouvelle vague de ventes arrive ?

## Points forts

- **Data profiling avant toute transformation** : chaque règle de nettoyage est justifiée par un chiffre
  ([`profiling/profiling_report.txt`](profiling/profiling_report.txt)).
- **Décisions de qualité documentées** : 16 décisions argumentées dans [`docs/DECISIONS.md`](docs/DECISIONS.md),
  dont un test d'imputation de segment rejeté sur des preuves statistiques.
- **Traçabilité complète** : colonnes techniques (`_ingestion_date`, `_source_file`, `_batch_id`),
  journal `bronze.load_log`, quarantaine avec raison de rejet.
- **Pipeline idempotent** : batch rechargeable sans effet de bord, micro-batch protégé contre le double
  chargement (empreinte MD5 en Bronze, `ON CONFLICT` en Silver).
- **Historisation SCD Type 2** des clients et modèle en étoile partitionné et indexé.

## Architecture

```
 data/raw/*.csv ──(BATCH)────────┐
                                 ├─► BRONZE ─► SILVER ─────────► GOLD ─► Power BI
 data/stream/*.json ─(MICRO-BATCH)┘   TEXT     nettoyage          étoile
                                      brut     quarantaine        index
                                               SCD2, dim_temps    partitions
```

## Structure du dépôt

| Dossier | Contenu |
|---|---|
| `data/raw/` | Sources d'origine, jamais modifiées |
| `data/stream/` | Flux web simulé (dates ramenées en 2024, voir décision Q13) |
| `profiling/` | Script de data profiling et rapport généré |
| `sql/` | Scripts du pipeline Bronze / Silver / Gold |
| `powerbi/` | Fichier `.pbix` et export PDF du dashboard |
| `docs/` | Journal des décisions, sortie `EXPLAIN ANALYZE` |
| `databricks/` | **Le même projet sur Databricks** (Auto Loader, Lakeflow Pipelines, Job, dashboard AI/BI), voir [`databricks/README.md`](databricks/README.md) |

> **Deux technologies, mêmes résultats.** Le pipeline existe en SQL classique (PostgreSQL + Power BI)
> et en Lakehouse moderne (Databricks). Les deux produisent les mêmes chiffres au centime près :
> 6 765 ventes, 17,29 % de quarantaine, CA de 16 133 227,82 TND.

## Exécution

Prérequis : PostgreSQL 18 (`psql`), Python 3.10+ avec pandas. **Toutes les commandes se lancent depuis la racine du dépôt.**

Sous Windows PowerShell, pour que les accents s'affichent correctement dans la console :
`[Console]::OutputEncoding = [System.Text.Encoding]::UTF8`

```powershell
# 1. Data profiling
pip install -r requirements.txt
python profiling/00_profiling.py

# 2. Bronze : création de vente_dw + chargement batch des CSV
psql -h localhost -U postgres -d postgres -f sql/01_bronze.sql

# 3. Bronze : micro-batch du flux web (relançable sans doublon)
psql -h localhost -U postgres -d vente_dw -f sql/01b_bronze_stream.sql

# 4. Silver : nettoyage, quarantaine, SCD2, dim_temps (relançable)
psql -h localhost -U postgres -d vente_dw -f sql/02_silver.sql

# 5. Gold : modèle en étoile partitionné et indexé (relançable)
psql -h localhost -U postgres -d vente_dw -f sql/03_gold.sql

# 6. Benchmark EXPLAIN ANALYZE avant / après index et partitions (sortie copiée pour le rapport)
psql -h localhost -U postgres -d vente_dw -f sql/04_benchmark.sql -L docs/captures/explain_analyze.log
```

### Pipeline automatisé (Partie 6)

```powershell
.\run_pipeline.bat        # seuil de quarantaine de l'énoncé : 5 %
.\run_pipeline.bat 20     # seuil justifié (voir docs/DECISIONS.md)
```

Enchaîne `01_bronze` → `01b_bronze_stream` → `02_silver` → `02b_quality_gate` → `03_gold`.
Le contrôle qualité est placé **avant** Gold : si le taux de quarantaine dépasse le seuil, le pipeline
s'arrête (code retour 2) et Gold, donc Power BI, garde son dernier état valide.
Codes retour : `0` succès, `1` erreur technique, `2` seuil dépassé. Chaque exécution écrit un journal
horodaté dans `logs/`. Le mot de passe est lu depuis `PGPASSWORD`, `pgpass.conf` ou demandé une seule
fois (saisie masquée) ; il n'est jamais écrit sur disque.

## Performance : index et partitionnement

Mesuré sur la table de faits dupliquée x150 (1 014 750 lignes), meilleur temps sur 5 exécutions,
sans parallélisme ([`sql/04_benchmark.sql`](sql/04_benchmark.sql)) :

| Requête | Sans index | Avec index | Gain |
|---|---|---|---|
| Ventes d'une journée (`date_key = …`) | 52,8 ms (Seq Scan) | 0,41 ms (Bitmap Index Scan) | **x129** |
| Ventes d'un client (`client_key = …`) | 47,5 ms (Seq Scan) | 0,86 ms (Bitmap Index Scan) | **x55** |

| Requête | Table simple | Table partitionnée par année | Gain |
|---|---|---|---|
| CA d'une année (`annee = 2024`) | 110,8 ms (lit 1 M lignes) | 81,7 ms (ne lit que la partition 2024) | x1,4 |

Sur les 6 765 lignes réelles, la table tient en quelques pages : les gains sont invisibles, d'où le volume amplifié.

## Avancement

- [x] Data profiling et décisions de qualité
- [x] Partie 1 : base `vente_dw`, schémas `bronze` / `silver` / `gold`
- [x] Partie 2 : Bronze (batch + micro-batch)
- [x] Partie 3 : Silver (nettoyage, quarantaine, SCD2, dim_temps)
- [x] Partie 4 : Gold (étoile, index, partitionnement, EXPLAIN ANALYZE)
- [ ] Partie 5 : Power BI (modèle, DAX, dashboard) : guide et mesures prêts ([`docs/POWERBI_GUIDE.md`](docs/POWERBI_GUIDE.md), [`powerbi/mesures.dax`](powerbi/mesures.dax)) ; `.pbix` à construire. Version Databricks : dashboard AI/BI déjà en place
- [x] Partie 6 : automatisation `run_pipeline.bat` + contrôle qualité

## Résultats clés du profiling

| Constat | Volume |
|---|---|
| Ventes rejetées en quarantaine | **17,72 %** (seuil de l'énoncé : 5 %, voir l'argumentaire dans DECISIONS.md) |
| Ventes sur produits absents du référentiel (101-108) | 582 |
| Ventes sur clients absents du référentiel (501-520) | 321 |
| Ventes sans devise (imputée selon le pays du client) | 1 302 |
| Vrai changement d'adresse client (SCD2) | 1 (client 2 : Londres → Paris) |

---
Projet réalisé dans le cadre de l'Atelier avancé, filière 3ID, ENET'Com Sfax (2026-2027).
