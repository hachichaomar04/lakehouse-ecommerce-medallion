-- =====================================================================================
-- SILVER : tables de correspondance (règles pilotées par les données, pas codées en dur)
-- Clé de rapprochement = majuscules, sans espaces de bord, sans accents.
-- =====================================================================================

-- 1.b + Q4 : pays
CREATE OR REFRESH MATERIALIZED VIEW silver.ref_pays
COMMENT 'Correspondance valeur source -> pays standardisé'
AS SELECT * FROM VALUES
  ('USA', 'USA'), ('US', 'USA'), ('UNITED STATES', 'USA'), ('ETATS-UNIS', 'USA'),
  ('TUNISIA', 'Tunisia'), ('TUNISIE', 'Tunisia'), ('TN', 'Tunisia'),
  ('MOROCCO', 'Morocco'), ('MAROC', 'Morocco'),
  ('UK', 'United Kingdom'), ('UNITED KINGDOM', 'United Kingdom'),
  ('FRANCE', 'France')
AS t(valeur_source, pays_std);

-- 1.c + Q5 : villes
CREATE OR REFRESH MATERIALIZED VIEW silver.ref_ville
COMMENT 'Correspondance valeur source -> ville standardisée'
AS SELECT * FROM VALUES
  ('TUNISS', 'TUNIS'), ('NY', 'NEW YORK'), ('NEW-YORK', 'NEW YORK'), ('CASA', 'CASABLANCA')
AS t(valeur_source, ville_std);

-- 1.e : devises
CREATE OR REFRESH MATERIALIZED VIEW silver.ref_devise
COMMENT 'Correspondance valeur source -> devise ISO'
AS SELECT * FROM VALUES
  ('EUR', 'EUR'), ('€', 'EUR'), ('USD', 'USD'), ('$', 'USD'), ('TND', 'TND'), ('DT', 'TND')
AS t(valeur_source, devise_std);

-- Q18 : périodes du ramadan (fichier de référence déposé dans le Volume)
CREATE OR REFRESH MATERIALIZED VIEW silver.ref_ramadan
COMMENT 'Dates du ramadan (Tunisie), 2026 prévisionnel'
AS SELECT
  CAST(annee AS INT)       AS annee,
  CAST(date_debut AS DATE) AS date_debut,
  CAST(date_fin AS DATE)   AS date_fin,
  remarque
FROM read_files('${landing_path}/ref_ramadan/', format => 'csv', header => true, inferColumnTypes => false);
