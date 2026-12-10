-- =====================================================================================
-- 02b_quality_gate.sql - PARTIE 6 : contrôle qualité entre Silver et Gold
--
-- Bloque la publication vers Gold (et donc Power BI) si le taux de quarantaine de la
-- dernière exécution Silver dépasse le seuil. Gold garde alors son dernier état valide.
--
-- Exécution :
--     psql -h localhost -U postgres -d vente_dw -v seuil=5 -f sql/02b_quality_gate.sql
-- Code retour : 0 = seuil respecté, 3 = seuil dépassé (ou erreur SQL).
-- =====================================================================================
\set ON_ERROR_STOP on
\encoding UTF8
SET client_min_messages = warning;

-- Seuil par défaut : 5 % (énoncé). Paramétrable avec -v seuil=...
\if :{?seuil}
\else
    \set seuil 5
\endif

SELECT run_id,
       taux_quarantaine_pct,
       :'seuil'::numeric                           AS seuil_pct,
       taux_quarantaine_pct > :'seuil'::numeric    AS seuil_depasse,
       lignes_quarantaine,
       lignes_bronze
FROM silver.qualite_run
ORDER BY run_id DESC
LIMIT 1 \gset

\echo ''
\echo 'Quality gate - taux de quarantaine :' :taux_quarantaine_pct '% (' :lignes_quarantaine '/' :lignes_bronze 'lignes) - seuil :' :seuil_pct '%'

\echo 'Detail des rejets :'
SELECT raison, count(*) AS lignes
FROM silver.quarantine, regexp_split_to_table(raison_rejet, ' \| ') AS raison
GROUP BY raison
ORDER BY lignes DESC;

\if :seuil_depasse
    \echo '>>> ECHEC : seuil depasse, Gold n est PAS mis a jour.'
    DO $$ BEGIN RAISE EXCEPTION 'Quality gate : taux de quarantaine au-dessus du seuil'; END $$;
\else
    \echo '>>> OK : seuil respecte, publication vers Gold autorisee.'
\endif
