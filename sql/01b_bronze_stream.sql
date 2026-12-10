-- =====================================================================================
-- 01b_bronze_stream.sql - PARTIE 2 (Bronze) : ingestion MICRO-BATCH du flux web
--
-- Simule l'arrivée horaire de nouvelles ventes (Ventes_stream_2024.json, une vente JSON par ligne).
-- Mode AJOUT : chaque exécution crée un nouveau _batch_id, rien n'est effacé.
--
-- Anti double chargement (décision Q14) :
--   - Bronze : un fichier déjà chargé avec succès (même empreinte MD5) est ignoré.
--   - Silver : INSERT ... ON CONFLICT (vente_id) DO NOTHING (dans 02_silver.sql).
--
-- Exécution (depuis la RACINE du projet) :
--     psql -h localhost -U postgres -d vente_dw -f sql/01b_bronze_stream.sql
-- Prérequis : 01_bronze.sql exécuté au moins une fois (tables et load_log créées).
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

-- 1. Lecture du fichier ligne par ligne, sans interprétation.
--    FORMAT csv avec délimiteur et guillemet improbables = chaque ligne entière dans "line".
CREATE TEMP TABLE stream_lines (n BIGSERIAL, line TEXT) ON COMMIT DROP;
\copy stream_lines (line) FROM 'data/stream/Ventes_stream_2024.json' WITH (FORMAT csv, DELIMITER E'\x01', QUOTE E'\x02', ENCODING 'UTF8')

-- 2. Empreinte du fichier et détection d'un chargement déjà réussi.
SELECT md5(string_agg(line, E'\n' ORDER BY n))  AS file_md5,
       count(*)                                  AS nb_lines
FROM stream_lines \gset

SELECT EXISTS (
    SELECT 1 FROM bronze.load_log
    WHERE mode = 'MICRO_BATCH' AND file_md5 = :'file_md5' AND status = 'SUCCESS'
) AS already_loaded \gset

INSERT INTO bronze.load_log (mode, source_files, file_md5)
VALUES ('MICRO_BATCH', 'data/stream/Ventes_stream_2024.json', :'file_md5')
RETURNING batch_id \gset

\if :already_loaded
    \echo '>>> Fichier déjà chargé (même MD5) : micro-batch ignoré, aucun doublon créé.'
    UPDATE bronze.load_log
    SET rows_loaded = 0, status = 'SKIPPED_ALREADY_LOADED', finished_at = clock_timestamp()
    WHERE batch_id = :batch_id;
\else
    -- 3. Extraction des champs. Une ligne qui n'est pas un objet JSON valide est quand
    --    même conservée (champs NULL, _raw_line rempli) : Silver la mettra en quarantaine.
    INSERT INTO bronze.ventes_stream_raw
        (vente_id, client_id, produit_id, date, quantite, montant, devise, source,
         _raw_line, _source_file, _batch_id)
    SELECT j ->> 'vente_id', j ->> 'client_id', j ->> 'produit_id', j ->> 'date',
           j ->> 'quantite', j ->> 'montant', j ->> 'devise', j ->> 'source',
           line, 'data/stream/Ventes_stream_2024.json', :batch_id
    FROM (
        SELECT n, line,
               CASE WHEN line IS JSON OBJECT THEN line::jsonb END AS j
        FROM stream_lines
        WHERE btrim(line) <> ''
    ) s
    ORDER BY n;

    UPDATE bronze.load_log
    SET rows_loaded = (SELECT count(*) FROM bronze.ventes_stream_raw WHERE _batch_id = :batch_id),
        status = 'SUCCESS', finished_at = clock_timestamp()
    WHERE batch_id = :batch_id;
    \echo '>>> Micro-batch chargé.'
\endif

COMMIT;

\echo '=== Flux web : lignes par batch ==='
SELECT l.batch_id, l.status, l.rows_loaded, l.started_at,
       (SELECT count(*) FROM bronze.ventes_stream_raw r
        WHERE r._batch_id = l.batch_id AND r.vente_id IS NULL) AS lignes_json_invalides
FROM bronze.load_log l
WHERE l.mode = 'MICRO_BATCH'
ORDER BY l.batch_id;
