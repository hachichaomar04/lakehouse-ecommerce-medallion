-- =====================================================================================
-- SILVER : produits, taux de change, dimension temps
-- =====================================================================================

-- 1.d + Q17 : catégorie en majuscules et sans accents (VÊTEMENTS = Vetements -> VETEMENTS)
CREATE OR REFRESH MATERIALIZED VIEW silver.produits (
  CONSTRAINT produit_id_present EXPECT (produit_id IS NOT NULL) ON VIOLATION DROP ROW
)
COMMENT 'Produits dédoublonnés, catégorie et devise standardisées'
AS SELECT
  try_cast(trim(p.produit_id) AS INT)                                           AS produit_id,
  nullif(trim(p.nom_produit), '')                                               AS nom_produit,
  coalesce(nullif(upper(translate(trim(p.categorie),
           'àâäéèêëîïôöùûüçÀÂÄÉÈÊËÎÏÔÖÙÛÜÇ', 'aaaeeeeiioouuucAAAEEEEIIOOUUUC')), ''), 'UNKNOWN') AS categorie,
  try_cast(trim(p.prix) AS DECIMAL(12, 2))                                      AS prix,
  rd.devise_std                                                                 AS devise,
  try_cast(trim(p.stock) AS INT)                                                AS stock,
  coalesce(try_cast(trim(p.stock) AS INT) < 0, false)                           AS stock_negatif  -- signalé, pas corrigé
FROM bronze.produits_raw p
LEFT JOIN silver.ref_devise rd ON rd.valeur_source = upper(trim(p.devise))
QUALIFY row_number() OVER (PARTITION BY try_cast(trim(p.produit_id) AS INT) ORDER BY p._ingestion_date DESC) = 1;

-- Taux de change typés, une ligne par (date, devise)
CREATE OR REFRESH MATERIALIZED VIEW silver.taux_change (
  CONSTRAINT taux_positif EXPECT (taux_vers_tnd > 0) ON VIOLATION DROP ROW
)
COMMENT 'Taux de change vers TND par jour et par devise'
AS SELECT
  try_to_date(trim(t.date), 'yyyy-MM-dd')              AS date,
  upper(trim(t.devise))                                AS devise,
  try_cast(trim(t.taux_vers_TND) AS DECIMAL(10, 4))    AS taux_vers_tnd
FROM bronze.taux_change_raw t
WHERE try_to_date(trim(t.date), 'yyyy-MM-dd') IS NOT NULL
QUALIFY row_number() OVER (
  PARTITION BY try_to_date(trim(t.date), 'yyyy-MM-dd'), upper(trim(t.devise))
  ORDER BY t._ingestion_date DESC) = 1;

-- 5. Dimension temps 2020 -> 2026 (date_key AAAAMMJJ, noms en français, ramadan via référence)
CREATE OR REFRESH MATERIALIZED VIEW silver.dim_temps
COMMENT 'Calendrier 2020-2026 avec week-end et ramadan'
AS WITH jours AS (
  SELECT explode(sequence(DATE'2020-01-01', DATE'2026-12-31', INTERVAL 1 DAY)) AS date
)
SELECT
  CAST(date_format(j.date, 'yyyyMMdd') AS INT)                                       AS date_key,
  j.date,
  year(j.date)                                                                       AS annee,
  quarter(j.date)                                                                    AS trimestre,
  month(j.date)                                                                      AS mois,
  element_at(array('Janvier', 'Février', 'Mars', 'Avril', 'Mai', 'Juin', 'Juillet', 'Août',
                   'Septembre', 'Octobre', 'Novembre', 'Décembre'), month(j.date))     AS nom_mois,
  element_at(array('Lundi', 'Mardi', 'Mercredi', 'Jeudi', 'Vendredi', 'Samedi', 'Dimanche'),
             weekday(j.date) + 1)                                                    AS jour_semaine,
  weekday(j.date) + 1                                                                AS num_jour_semaine,  -- 1 = lundi
  weekday(j.date) >= 5                                                               AS is_weekend,
  r.annee IS NOT NULL                                                                AS is_ramadan
FROM jours j
LEFT JOIN silver.ref_ramadan r ON j.date BETWEEN r.date_debut AND r.date_fin;
