-- =====================================================================================
-- GOLD : modèle en étoile (Partie 4) - pipeline séparé, lancé seulement si le contrôle
-- qualité est passé (Q25).
--
--                      gold.dim_temps
--                            |
--  gold.dim_clients ---- gold.fact_ventes ---- gold.dim_produits
--  (SCD2 complète)       (liquid clustering)   (SCD1)
--  gold.dim_clients_current (vue : versions courantes)
--
-- Index et PARTITION BY RANGE n'existent pas sur Delta : on utilise le liquid clustering
-- (CLUSTER BY), qui range physiquement les données selon les colonnes filtrées et permet
-- d'ignorer les fichiers inutiles (data skipping) - l'équivalent des index + partitions.
-- =====================================================================================

CREATE OR REFRESH MATERIALIZED VIEW gold.dim_temps
COMMENT 'Dimension temps 2020-2026 (copie de Silver, Power BI / dashboard ne lisent que gold)'
AS SELECT * FROM silver.dim_temps;

-- SCD Type 1 : une ligne par produit, valeurs courantes uniquement (on écrase)
CREATE OR REFRESH MATERIALIZED VIEW gold.dim_produits
COMMENT 'Dimension produits SCD1'
AS SELECT
  produit_id AS produit_key,      -- clé stable : l'identifiant métier est unique et entier
  produit_id, nom_produit, categorie, prix, devise, stock
FROM silver.produits;

-- SCD Type 2 complète (Q16 / Q23) : la table de faits pointe vers la version du client
-- valable à la date de la vente.
CREATE OR REFRESH MATERIALIZED VIEW gold.dim_clients
COMMENT 'Dimension clients SCD2 (toutes les versions)'
AS SELECT client_key, client_id, nom, ville, pays, segment, date_debut, date_fin, is_current
FROM silver.dim_clients_scd2;

-- 1.c : vue des versions courantes (1 ligne par client)
CREATE VIEW gold.dim_clients_current
COMMENT 'Version courante de chaque client. Pour l historique, utiliser gold.dim_clients.'
AS SELECT client_key, client_id, nom, ville, pays, segment, date_debut
FROM gold.dim_clients
WHERE is_current;

-- 1.a + 2. + 3. : table de faits, clustering sur les colonnes de filtre/jointure
CREATE OR REFRESH MATERIALIZED VIEW gold.fact_ventes (
  CONSTRAINT client_rattache  EXPECT (client_key IS NOT NULL)  ON VIOLATION FAIL UPDATE,
  CONSTRAINT produit_rattache EXPECT (produit_key IS NOT NULL) ON VIOLATION FAIL UPDATE
)
CLUSTER BY (annee, date_key, client_key)
COMMENT 'Table de faits des ventes (grain : une ligne de vente ou de retour)'
AS SELECT
  v.vente_id,
  coalesce(h.client_key, cur.client_key)              AS client_key,
  p.produit_key,
  CAST(date_format(v.date_vente, 'yyyyMMdd') AS INT)  AS date_key,
  year(v.date_vente)                                  AS annee,
  v.quantite,
  v.montant_tnd,
  v.montant_eur,
  v.type_vente,
  v.source
FROM silver.ventes v
JOIN gold.dim_produits p ON p.produit_id = v.produit_id
LEFT JOIN gold.dim_clients h   ON h.client_id = v.client_id
                              AND v.date_vente >= h.date_debut AND v.date_vente < h.date_fin
LEFT JOIN gold.dim_clients cur ON cur.client_id = v.client_id AND cur.is_current;
