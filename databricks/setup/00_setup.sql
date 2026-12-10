-- =====================================================================================
-- 00_setup.sql - Version Databricks : catalogue, schémas Medallion et zone de dépôt
--
-- Exécuté une seule fois (SQL editor ou CLI). Sur Free Edition, le catalogue doit être
-- créé en SQL : la CLI `catalogs create` exige un emplacement de stockage explicite.
-- =====================================================================================
CREATE CATALOG IF NOT EXISTS tp2_vente_dw
  COMMENT 'TP2 Lakehouse e-commerce (Medallion) - version Databricks';

CREATE SCHEMA IF NOT EXISTS tp2_vente_dw.bronze COMMENT 'Données brutes ingérées par Auto Loader';
CREATE SCHEMA IF NOT EXISTS tp2_vente_dw.silver COMMENT 'Données nettoyées, quarantaine, SCD2, dim_temps';
CREATE SCHEMA IF NOT EXISTS tp2_vente_dw.gold   COMMENT 'Modèle en étoile exposé au dashboard';

-- Zone de dépôt des fichiers sources (un sous-dossier par source)
CREATE VOLUME IF NOT EXISTS tp2_vente_dw.bronze.landing
  COMMENT 'Fichiers sources : clients/, produits/, ventes/, taux_change/, ventes_stream/, ref_ramadan/';
