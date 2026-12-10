-- =====================================================================================
-- 04_benchmark.sql - PARTIE 4.4 : EXPLAIN ANALYZE avant / après index et partitionnement
--
-- Pourquoi un volume amplifié : avec 6 765 lignes, la table tient en quelques pages et
-- PostgreSQL préfère (à raison) un parcours séquentiel ; l'index ne change presque rien.
-- On duplique donc la table de faits x150 (~1 million de lignes) dans un schéma "bench"
-- jetable, pour mesurer l'effet réel des index et des partitions.
--
-- Exécution (depuis la RACINE du projet), avec copie de la sortie pour le rapport :
--     psql -h localhost -U postgres -d vente_dw -f sql/04_benchmark.sql -L docs/captures/explain_analyze.log
-- Prérequis : 03_gold.sql exécuté.
-- =====================================================================================
\set ON_ERROR_STOP on
\encoding UTF8
\c vente_dw
-- \c ouvre une nouvelle connexion : l'encodage client doit être redéfini juste après
\encoding UTF8
SET client_min_messages = warning;
-- Mesures comparables : pas de parallélisme (sinon le gain dépend du nombre de cœurs)
SET max_parallel_workers_per_gather = 0;

CREATE SCHEMA IF NOT EXISTS bench;
DROP TABLE IF EXISTS bench.fact_ventes, bench.fact_ventes_part CASCADE;

CREATE TABLE IF NOT EXISTS bench.resultats (
    run_at     TIMESTAMP NOT NULL DEFAULT NOW(),
    requete    TEXT NOT NULL,
    scenario   TEXT NOT NULL,
    plan       TEXT NOT NULL,
    temps_ms   NUMERIC NOT NULL
);
TRUNCATE bench.resultats;

-- Meilleur temps sur n exécutions (cache chaud) + type du nœud principal du plan
DROP FUNCTION IF EXISTS bench.mesurer(TEXT, TEXT, TEXT, INT);
CREATE OR REPLACE PROCEDURE bench.mesurer(p_requete TEXT, p_scenario TEXT, p_sql TEXT, p_n INT DEFAULT 5)
LANGUAGE plpgsql AS $$
DECLARE
    v_plan JSON;
    v_ms   NUMERIC;
    v_best NUMERIC;
    v_node TEXT;
BEGIN
    FOR i IN 1..p_n LOOP
        EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || p_sql INTO v_plan;
        v_ms := (v_plan -> 0 ->> 'Execution Time')::numeric;
        IF v_best IS NULL OR v_ms < v_best THEN
            v_best := v_ms;
            -- nœuds du plan qui lisent réellement une table (Seq Scan, Index Scan, ...)
            SELECT string_agg(DISTINCT t #>> '{}', ' + ')
            INTO v_node
            FROM jsonb_path_query(v_plan::jsonb, 'lax $.**."Node Type"') AS t
            WHERE t #>> '{}' ~ 'Scan';
        END IF;
    END LOOP;
    INSERT INTO bench.resultats (requete, scenario, plan, temps_ms)
    VALUES (p_requete, p_scenario, v_node, round(v_best, 2));
END $$;

-- -------------------------------------------------------------------------------------
-- Jeu de test : fact_ventes x150, SANS index et SANS partition
-- -------------------------------------------------------------------------------------
CREATE TABLE bench.fact_ventes AS
SELECT f.vente_id + k * 100000 AS vente_id, f.client_key, f.produit_key, f.date_key, f.annee,
       f.quantite, f.montant_tnd, f.montant_eur, f.type_vente
FROM gold.fact_ventes f
CROSS JOIN generate_series(0, 149) AS k;
ANALYZE bench.fact_ventes;

SELECT count(*) AS lignes_bench, pg_size_pretty(pg_total_relation_size('bench.fact_ventes')) AS taille
FROM bench.fact_ventes;

-- Requêtes typiques d'un dashboard
\set q1 'SELECT count(*), sum(montant_tnd) FROM bench.fact_ventes WHERE date_key = 20240315'
\set q2 'SELECT count(*), sum(montant_tnd) FROM bench.fact_ventes WHERE client_key = 42'

-- =====================================================================================
-- AVANT index
-- =====================================================================================
\echo ''
\echo '################ AVANT INDEX : Q1 = ventes d''une journée ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*), sum(montant_tnd) FROM bench.fact_ventes WHERE date_key = 20240315;
CALL bench.mesurer('Q1 ventes d''une journée', '1. sans index', :'q1');

\echo '################ AVANT INDEX : Q2 = ventes d''un client ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*), sum(montant_tnd) FROM bench.fact_ventes WHERE client_key = 42;
CALL bench.mesurer('Q2 ventes d''un client', '1. sans index', :'q2');

-- =====================================================================================
-- APRÈS index (mêmes index que gold.fact_ventes)
-- =====================================================================================
CREATE INDEX idx_bench_date    ON bench.fact_ventes (date_key);
CREATE INDEX idx_bench_client  ON bench.fact_ventes (client_key);
CREATE INDEX idx_bench_produit ON bench.fact_ventes (produit_key);
ANALYZE bench.fact_ventes;

\echo ''
\echo '################ APRÈS INDEX : Q1 = ventes d''une journée ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*), sum(montant_tnd) FROM bench.fact_ventes WHERE date_key = 20240315;
CALL bench.mesurer('Q1 ventes d''une journée', '2. avec index', :'q1');

\echo '################ APRÈS INDEX : Q2 = ventes d''un client ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*), sum(montant_tnd) FROM bench.fact_ventes WHERE client_key = 42;
CALL bench.mesurer('Q2 ventes d''un client', '2. avec index', :'q2');

-- =====================================================================================
-- PARTITIONNEMENT : Q3 = CA d'une année (l'index n'aide pas, la partition oui)
-- =====================================================================================
CREATE TABLE bench.fact_ventes_part (LIKE bench.fact_ventes) PARTITION BY RANGE (annee);
CREATE TABLE bench.fact_ventes_part_2023 PARTITION OF bench.fact_ventes_part FOR VALUES FROM (2023) TO (2024);
CREATE TABLE bench.fact_ventes_part_2024 PARTITION OF bench.fact_ventes_part FOR VALUES FROM (2024) TO (2025);
CREATE TABLE bench.fact_ventes_part_def  PARTITION OF bench.fact_ventes_part DEFAULT;
INSERT INTO bench.fact_ventes_part SELECT * FROM bench.fact_ventes;
ANALYZE bench.fact_ventes_part;

\echo ''
\echo '################ SANS PARTITION : Q3 = CA de l''année 2024 ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT sum(montant_tnd) FROM bench.fact_ventes WHERE annee = 2024;
CALL bench.mesurer('Q3 CA d''une année', '2. avec index', 'SELECT sum(montant_tnd) FROM bench.fact_ventes WHERE annee = 2024');

\echo '################ AVEC PARTITION : Q3 = CA de l''année 2024 ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT sum(montant_tnd) FROM bench.fact_ventes_part WHERE annee = 2024;
CALL bench.mesurer('Q3 CA d''une année', '3. partitionnée', 'SELECT sum(montant_tnd) FROM bench.fact_ventes_part WHERE annee = 2024');

-- =====================================================================================
-- Sur la vraie table gold.fact_ventes (6 765 lignes) : élagage des partitions + index
-- =====================================================================================
\echo ''
\echo '################ gold.fact_ventes réelle : Q1 ################'
EXPLAIN (ANALYZE, BUFFERS) SELECT count(*), sum(montant_tnd) FROM gold.fact_ventes WHERE date_key = 20240315 AND annee = 2024;

-- =====================================================================================
-- Synthèse pour le rapport
-- =====================================================================================
\echo ''
\echo '################ SYNTHÈSE (meilleur temps sur 5 exécutions) ################'
SELECT r.requete, r.scenario, r.plan, r.temps_ms,
       round(first_value(r.temps_ms) OVER w / NULLIF(r.temps_ms, 0), 1) AS gain_x
FROM bench.resultats r
WINDOW w AS (PARTITION BY r.requete ORDER BY r.scenario)
ORDER BY r.requete, r.scenario;

-- Nettoyage : on garde les résultats, on supprime le million de lignes de test
DROP TABLE bench.fact_ventes, bench.fact_ventes_part CASCADE;
