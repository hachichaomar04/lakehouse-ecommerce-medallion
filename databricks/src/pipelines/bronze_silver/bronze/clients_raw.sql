-- BRONZE : Clients.csv brut
-- Auto Loader (STREAM read_files) : chaque fichier déposé n'est lu qu'une seule fois.
-- inferColumnTypes => false : tout reste en STRING pour ne rien perdre (Partie 2.1).
-- Colonnes techniques (Partie 2.3) : _ingestion_date, _source_file ; le numéro de lot
-- est l'update du pipeline (visible dans l'event log), l'heure du fichier est conservée.
CREATE OR REFRESH STREAMING TABLE bronze.clients_raw
COMMENT 'Clients.csv brut'
AS SELECT
  *,
  current_timestamp()                   AS _ingestion_date,
  _metadata.file_path                   AS _source_file,
  _metadata.file_modification_time      AS _file_modification_time
FROM STREAM read_files(
  '${landing_path}/clients/',
  format => 'csv', header => true, inferColumnTypes => false
);
