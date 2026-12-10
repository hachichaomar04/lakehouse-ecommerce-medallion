-- =====================================================================================
-- 01_bronze.sql - PARTIE 1 (setup) + PARTIE 2 (Bronze : ingestion brute, mode BATCH)
--
-- Principe Bronze : copie fidèle des sources. Tout est en TEXT, aucune règle métier,
-- aucune ligne rejetée. Le nettoyage est fait en Silver (02_silver.sql).
--
-- Exécution (depuis la RACINE du projet, car \copy lit les chemins relatifs au dossier courant) :
--     psql -h localhost -U postgres -d postgres -f sql/01_bronze.sql
--
-- Idempotent : les 4 CSV sont des instantanés complets -> TRUNCATE + rechargement.
-- Le flux web (ventes_stream_raw) est en ajout seulement : il est chargé par
-- 01b_bronze_stream.sql et n'est jamais vidé ici.
-- =====================================================================================
\set ON_ERROR_STOP on
\encoding UTF8
\timing off

-- -------------------------------------------------------------------------------------
-- PARTIE 1 - Base vente_dw et schémas Medallion
-- -------------------------------------------------------------------------------------
-- CREATE DATABASE ne supporte pas IF NOT EXISTS : on le génère seulement si besoin.
SELECT 'CREATE DATABASE vente_dw ENCODING ''UTF8'''
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'vente_dw') \gexec

\c vente_dw
-- \c ouvre une nouvelle connexion : l'encodage client doit être redéfini juste après
-- (sinon psql reprend celui de la console Windows, WIN1252, et les accents échouent).
\encoding UTF8
-- Masque les NOTICE « existe déjà » des IF NOT EXISTS : seuls avertissements et erreurs s'affichent.
SET client_min_messages = warning;

CREATE SCHEMA IF NOT EXISTS bronze;
CREATE SCHEMA IF NOT EXISTS silver;
CREATE SCHEMA IF NOT EXISTS gold;

COMMENT ON SCHEMA bronze IS 'Données brutes, tout en TEXT, traçabilité complète';
COMMENT ON SCHEMA silver IS 'Données nettoyées, typées, conformes, SCD2 + quarantaine';
COMMENT ON SCHEMA gold   IS 'Modèle en étoile exposé à Power BI';

-- -------------------------------------------------------------------------------------
-- Journal des chargements : un batch_id par exécution (BATCH ou MICRO_BATCH)
-- -------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bronze.load_log (
    batch_id     SERIAL PRIMARY KEY,
    mode         TEXT NOT NULL CHECK (mode IN ('BATCH', 'MICRO_BATCH')),
    source_files TEXT NOT NULL,
    file_md5     TEXT,                      -- empreinte du fichier (anti double chargement du flux)
    rows_loaded  INT,
    status       TEXT NOT NULL DEFAULT 'RUNNING',
    started_at   TIMESTAMP NOT NULL DEFAULT NOW(),
    finished_at  TIMESTAMP
);

-- -------------------------------------------------------------------------------------
-- PARTIE 2.1 + 2.3 - Tables brutes : colonnes sources en TEXT + 3 colonnes techniques
-- -------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bronze.clients_raw (
    client_id        TEXT,
    nom              TEXT,
    ville            TEXT,
    pays             TEXT,
    segment          TEXT,
    email            TEXT,
    date_inscription TEXT,
    _ingestion_date  TIMESTAMP DEFAULT NOW(),
    _source_file     TEXT,
    _batch_id        INT
);

CREATE TABLE IF NOT EXISTS bronze.produits_raw (
    produit_id      TEXT,
    nom_produit     TEXT,
    categorie       TEXT,
    prix            TEXT,
    devise          TEXT,
    stock           TEXT,
    _ingestion_date TIMESTAMP DEFAULT NOW(),
    _source_file    TEXT,
    _batch_id       INT
);

CREATE TABLE IF NOT EXISTS bronze.ventes_raw (
    vente_id        TEXT,
    client_id       TEXT,
    produit_id      TEXT,
    date            TEXT,
    quantite        TEXT,
    montant         TEXT,
    devise          TEXT,
    _ingestion_date TIMESTAMP DEFAULT NOW(),
    _source_file    TEXT,
    _batch_id       INT
);

CREATE TABLE IF NOT EXISTS bronze.taux_change_raw (
    date            TEXT,
    devise          TEXT,
    taux_vers_tnd   TEXT,
    _ingestion_date TIMESTAMP DEFAULT NOW(),
    _source_file    TEXT,
    _batch_id       INT
);

-- Flux web (JSON lignes). _raw_line garde la ligne d'origine : si le site ajoute un champ
-- ou envoie un JSON invalide, rien n'est perdu.
CREATE TABLE IF NOT EXISTS bronze.ventes_stream_raw (
    vente_id        TEXT,
    client_id       TEXT,
    produit_id      TEXT,
    date            TEXT,
    quantite        TEXT,
    montant         TEXT,
    devise          TEXT,
    source          TEXT,
    _raw_line       TEXT,
    _ingestion_date TIMESTAMP DEFAULT NOW(),
    _source_file    TEXT,
    _batch_id       INT
);

-- -------------------------------------------------------------------------------------
-- PARTIE 2.2 - Chargement BATCH des 4 CSV (transaction : tout ou rien)
-- FORCE_NOT_NULL * : une cellule vide reste '' (pas NULL) -> on ne perd pas la nuance
-- entre "cellule vide dans le fichier" et "colonne absente".
-- -------------------------------------------------------------------------------------
BEGIN;

INSERT INTO bronze.load_log (mode, source_files)
VALUES ('BATCH', 'Clients.csv, Produits.csv, Ventes.csv, Taux_change.csv')
RETURNING batch_id \gset

TRUNCATE bronze.clients_raw, bronze.produits_raw, bronze.ventes_raw, bronze.taux_change_raw;

\copy bronze.clients_raw (client_id, nom, ville, pays, segment, email, date_inscription) FROM 'data/raw/Clients.csv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8', FORCE_NOT_NULL *)
\copy bronze.produits_raw (produit_id, nom_produit, categorie, prix, devise, stock) FROM 'data/raw/Produits.csv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8', FORCE_NOT_NULL *)
\copy bronze.ventes_raw (vente_id, client_id, produit_id, date, quantite, montant, devise) FROM 'data/raw/Ventes.csv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8', FORCE_NOT_NULL *)
\copy bronze.taux_change_raw (date, devise, taux_vers_tnd) FROM 'data/raw/Taux_change.csv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8', FORCE_NOT_NULL *)

-- Colonnes techniques renseignées pour les lignes de ce batch
UPDATE bronze.clients_raw     SET _source_file = 'data/raw/Clients.csv',     _batch_id = :batch_id WHERE _batch_id IS NULL;
UPDATE bronze.produits_raw    SET _source_file = 'data/raw/Produits.csv',    _batch_id = :batch_id WHERE _batch_id IS NULL;
UPDATE bronze.ventes_raw      SET _source_file = 'data/raw/Ventes.csv',      _batch_id = :batch_id WHERE _batch_id IS NULL;
UPDATE bronze.taux_change_raw SET _source_file = 'data/raw/Taux_change.csv', _batch_id = :batch_id WHERE _batch_id IS NULL;

UPDATE bronze.load_log
SET rows_loaded = (SELECT count(*) FROM bronze.clients_raw)  + (SELECT count(*) FROM bronze.produits_raw)
                + (SELECT count(*) FROM bronze.ventes_raw)   + (SELECT count(*) FROM bronze.taux_change_raw),
    status      = 'SUCCESS',
    finished_at = clock_timestamp()
WHERE batch_id = :batch_id;

COMMIT;

-- -------------------------------------------------------------------------------------
-- Contrôle : nombre de lignes chargées vs nombre de lignes des fichiers (hors en-tête)
-- -------------------------------------------------------------------------------------
\echo '=== Bronze : contrôle de complétude du chargement ==='
SELECT t.table_bronze, t.lignes_chargees, t.lignes_attendues,
       CASE WHEN t.lignes_chargees = t.lignes_attendues THEN 'OK' ELSE 'ÉCART' END AS controle
FROM (
    SELECT 'clients_raw'     AS table_bronze, count(*) AS lignes_chargees, 542  AS lignes_attendues FROM bronze.clients_raw
    UNION ALL SELECT 'produits_raw',    count(*), 100  FROM bronze.produits_raw
    UNION ALL SELECT 'ventes_raw',      count(*), 8100 FROM bronze.ventes_raw
    UNION ALL SELECT 'taux_change_raw', count(*), 2190 FROM bronze.taux_change_raw
) t;

SELECT batch_id, mode, rows_loaded, status, started_at, finished_at
FROM bronze.load_log ORDER BY batch_id DESC LIMIT 5;
