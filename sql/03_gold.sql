-- =====================================================================================
-- 03_gold.sql - PARTIE 4 : Gold = modèle en étoile + index + partitionnement
--
--                       gold.dim_temps
--                             |
--   gold.dim_clients ---- gold.fact_ventes ---- gold.dim_produits
--   (SCD2 complète)       (partitionnée/année)   (SCD1)
--   gold.dim_clients_current (vue : version courante seulement)
--
-- Exécution (depuis la RACINE du projet) :
--     psql -h localhost -U postgres -d vente_dw -f sql/03_gold.sql
--
-- Stratégie : dimensions mises à jour par UPSERT (clés stables d'une exécution à l'autre,
-- donc les rapports Power BI ne cassent pas), table de faits reconstruite depuis Silver.
-- Une seule transaction : en cas d'erreur, Gold reste inchangé.
-- =====================================================================================
\set ON_ERROR_STOP on
\encoding UTF8
\c vente_dw
-- \c ouvre une nouvelle connexion : l'encodage client doit être redéfini juste après
-- (sinon psql reprend celui de la console Windows, WIN1252, et les accents échouent).
\encoding UTF8
-- Masque les NOTICE « existe déjà » des IF NOT EXISTS : seuls avertissements et erreurs s'affichent.
SET client_min_messages = warning;

BEGIN;

-- =====================================================================================
-- 1. DIMENSION TEMPS (copie de silver.dim_temps : Power BI n'importe que le schéma gold)
-- =====================================================================================
CREATE TABLE IF NOT EXISTS gold.dim_temps (
    date_key         INT PRIMARY KEY,
    date             DATE NOT NULL UNIQUE,
    annee            SMALLINT NOT NULL,
    trimestre        SMALLINT NOT NULL,
    mois             SMALLINT NOT NULL,
    nom_mois         TEXT NOT NULL,
    jour_semaine     TEXT NOT NULL,
    num_jour_semaine SMALLINT NOT NULL,
    is_weekend       BOOLEAN NOT NULL,
    is_ramadan       BOOLEAN NOT NULL
);

INSERT INTO gold.dim_temps
SELECT date_key, date, annee, trimestre, mois, nom_mois, jour_semaine, num_jour_semaine,
       is_weekend, is_ramadan
FROM silver.dim_temps
ON CONFLICT (date_key) DO UPDATE
SET is_weekend = EXCLUDED.is_weekend, is_ramadan = EXCLUDED.is_ramadan,
    nom_mois = EXCLUDED.nom_mois, jour_semaine = EXCLUDED.jour_semaine;

-- =====================================================================================
-- 2. DIMENSION PRODUITS - SCD Type 1 (1.b) : une ligne par produit, on écrase
-- =====================================================================================
CREATE TABLE IF NOT EXISTS gold.dim_produits (
    produit_key SERIAL PRIMARY KEY,           -- clé technique stable
    produit_id  INT NOT NULL UNIQUE,          -- clé métier
    nom_produit TEXT,
    categorie   TEXT NOT NULL,
    prix        NUMERIC(12, 2),
    devise      TEXT,
    stock       INT,
    _updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

INSERT INTO gold.dim_produits (produit_id, nom_produit, categorie, prix, devise, stock)
SELECT produit_id, nom_produit, categorie, prix, devise, stock
FROM silver.produits
ON CONFLICT (produit_id) DO UPDATE                         -- SCD1 : écrasement sans historique
SET nom_produit = EXCLUDED.nom_produit,
    categorie   = EXCLUDED.categorie,
    prix        = EXCLUDED.prix,
    devise      = EXCLUDED.devise,
    stock       = EXCLUDED.stock,
    _updated_at = NOW()
WHERE (gold.dim_produits.nom_produit, gold.dim_produits.categorie, gold.dim_produits.prix,
       gold.dim_produits.devise, gold.dim_produits.stock)
      IS DISTINCT FROM
      (EXCLUDED.nom_produit, EXCLUDED.categorie, EXCLUDED.prix, EXCLUDED.devise, EXCLUDED.stock);

-- =====================================================================================
-- 3. DIMENSION CLIENTS - SCD Type 2 complète (Q16) + vue des versions courantes (1.c)
--    client_key repris de Silver : une vente reste liée à la version valable à sa date.
-- =====================================================================================
CREATE TABLE IF NOT EXISTS gold.dim_clients (
    client_key INT PRIMARY KEY,
    client_id  INT NOT NULL,
    nom        TEXT,
    ville      TEXT NOT NULL,
    pays       TEXT NOT NULL,
    segment    TEXT NOT NULL,
    date_debut DATE NOT NULL,
    date_fin   DATE NOT NULL,
    is_current BOOLEAN NOT NULL
);

INSERT INTO gold.dim_clients
SELECT client_key, client_id, nom, ville, pays, segment, date_debut, date_fin, is_current
FROM silver.dim_clients_scd2
ON CONFLICT (client_key) DO UPDATE
SET nom = EXCLUDED.nom, ville = EXCLUDED.ville, pays = EXCLUDED.pays, segment = EXCLUDED.segment,
    date_debut = EXCLUDED.date_debut, date_fin = EXCLUDED.date_fin, is_current = EXCLUDED.is_current;

CREATE OR REPLACE VIEW gold.dim_clients_current AS
SELECT client_key, client_id, nom, ville, pays, segment, date_debut
FROM gold.dim_clients
WHERE is_current;

COMMENT ON VIEW gold.dim_clients_current IS
    'Version courante de chaque client (1 ligne par client). Pour les analyses historiques, '
    'relier fact_ventes à gold.dim_clients (SCD2 complète).';

-- =====================================================================================
-- 4. TABLE DE FAITS partitionnée par année (1.a + 3.)
--    La clé de partition doit faire partie de la clé primaire : PK (vente_id, annee).
-- =====================================================================================
CREATE TABLE IF NOT EXISTS gold.fact_ventes (
    vente_id    INT NOT NULL,
    client_key  INT NOT NULL REFERENCES gold.dim_clients (client_key),
    produit_key INT NOT NULL REFERENCES gold.dim_produits (produit_key),
    date_key    INT NOT NULL REFERENCES gold.dim_temps (date_key),
    annee       SMALLINT NOT NULL,
    quantite    INT NOT NULL,
    montant_tnd NUMERIC(14, 2) NOT NULL,
    montant_eur NUMERIC(14, 2) NOT NULL,
    type_vente  TEXT NOT NULL CHECK (type_vente IN ('VENTE', 'RETOUR')),
    source      TEXT NOT NULL,
    PRIMARY KEY (vente_id, annee)
) PARTITION BY RANGE (annee);

-- Une partition par année de dim_temps (2020 -> 2026) + une partition par défaut de sécurité
DO $$
DECLARE y INT;
BEGIN
    FOR y IN SELECT DISTINCT annee FROM gold.dim_temps ORDER BY 1 LOOP
        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS gold.fact_ventes_%s PARTITION OF gold.fact_ventes
             FOR VALUES FROM (%s) TO (%s)', y, y, y + 1);
    END LOOP;
END $$;
CREATE TABLE IF NOT EXISTS gold.fact_ventes_default PARTITION OF gold.fact_ventes DEFAULT;

-- 2. Index : créés sur la table mère, PostgreSQL les propage à chaque partition
CREATE INDEX IF NOT EXISTS idx_fact_date    ON gold.fact_ventes (date_key);
CREATE INDEX IF NOT EXISTS idx_fact_client  ON gold.fact_ventes (client_key);
CREATE INDEX IF NOT EXISTS idx_fact_produit ON gold.fact_ventes (produit_key);

-- Chargement : reconstruction complète depuis Silver (source de vérité, rapide et rejouable)
TRUNCATE gold.fact_ventes;

INSERT INTO gold.fact_ventes (vente_id, client_key, produit_key, date_key, annee, quantite,
                              montant_tnd, montant_eur, type_vente, source)
SELECT v.vente_id,
       c.client_key,
       p.produit_key,
       to_char(v.date_vente, 'YYYYMMDD')::int,
       extract(year FROM v.date_vente)::smallint,
       v.quantite,
       v.montant_tnd,
       v.montant_eur,
       v.type_vente,
       v.source
FROM silver.ventes v
JOIN gold.dim_produits p ON p.produit_id = v.produit_id
-- Q16 : version du client valable à la date de la vente ; à défaut (vente antérieure à la
-- première version connue), la version courante.
CROSS JOIN LATERAL (
    SELECT d.client_key
    FROM gold.dim_clients d
    WHERE d.client_id = v.client_id
    ORDER BY (v.date_vente >= d.date_debut AND v.date_vente < d.date_fin) DESC, d.is_current DESC
    LIMIT 1
) c;

ANALYZE gold.fact_ventes;
ANALYZE gold.dim_clients;
ANALYZE gold.dim_produits;
ANALYZE gold.dim_temps;

COMMIT;

-- =====================================================================================
-- Contrôles
-- =====================================================================================
\echo '=== Gold : volumes ==='
SELECT 'dim_temps' AS table_gold, count(*) AS lignes FROM gold.dim_temps
UNION ALL SELECT 'dim_produits',        count(*) FROM gold.dim_produits
UNION ALL SELECT 'dim_clients',         count(*) FROM gold.dim_clients
UNION ALL SELECT 'dim_clients_current', count(*) FROM gold.dim_clients_current
UNION ALL SELECT 'fact_ventes',         count(*) FROM gold.fact_ventes;

\echo '=== Répartition par partition ==='
SELECT tableoid::regclass AS partition, count(*) AS lignes,
       round(sum(montant_tnd)) AS ca_net_tnd
FROM gold.fact_ventes
GROUP BY 1 ORDER BY 1;

\echo '=== Réconciliation Silver -> Gold (doit être identique) ==='
SELECT (SELECT count(*) FROM silver.ventes)                AS lignes_silver,
       (SELECT count(*) FROM gold.fact_ventes)             AS lignes_gold,
       (SELECT sum(montant_tnd) FROM silver.ventes)        AS ca_silver,
       (SELECT sum(montant_tnd) FROM gold.fact_ventes)     AS ca_gold;

\echo '=== Ventes du client 2 rattachées à chaque version (SCD2) ==='
SELECT d.ville, d.date_debut, d.date_fin, count(*) AS nb_ventes,
       min(t.date) AS premiere_vente, max(t.date) AS derniere_vente
FROM gold.fact_ventes f
JOIN gold.dim_clients d ON d.client_key = f.client_key
JOIN gold.dim_temps t   ON t.date_key  = f.date_key
WHERE d.client_id = 2
GROUP BY d.ville, d.date_debut, d.date_fin
ORDER BY d.date_debut;
