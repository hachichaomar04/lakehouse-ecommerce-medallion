-- BRONZE : flux web (JSON lignes) - micro-batch
-- Auto Loader (STREAM read_files) : à chaque exécution, seuls les NOUVEAUX fichiers déposés
-- dans ventes_stream/ sont lus. Relancer le pipeline ne recharge jamais un fichier (Q14).
-- Schéma explicite en STRING : le dossier peut être vide au premier lancement, et un champ
-- inattendu envoyé par le site n'est pas perdu (_rescued_data).
-- Colonnes techniques (Partie 2.3) : _ingestion_date, _source_file.
CREATE OR REFRESH STREAMING TABLE bronze.ventes_stream_raw
COMMENT 'Flux web (JSON lignes) - micro-batch : seuls les nouveaux fichiers sont lus'
AS SELECT
  *,
  current_timestamp()                   AS _ingestion_date,
  _metadata.file_path                   AS _source_file,
  _metadata.file_modification_time      AS _file_modification_time
FROM STREAM read_files(
  '${landing_path}/ventes_stream/',
  format => 'json',
  schema => 'vente_id STRING, client_id STRING, produit_id STRING, date STRING, quantite STRING, montant STRING, devise STRING, source STRING',
  rescuedDataColumn => '_rescued_data'
);
