-- =====================================================================================
-- SILVER : clients standardisés, quarantaine des lignes sans clé, SCD Type 2
-- =====================================================================================

-- Vue de travail : standardisation de chaque ligne Bronze (pays, ville, segment, dates)
CREATE TEMPORARY VIEW clients_std AS
WITH n AS (
  SELECT
    c.*,
    upper(translate(trim(c.ville),   'àâäéèêëîïôöùûüçÀÂÄÉÈÊËÎÏÔÖÙÛÜÇ', 'aaaeeeeiioouuucAAAEEEEIIOOUUUC')) AS ville_n,
    upper(translate(trim(c.pays),    'àâäéèêëîïôöùûüçÀÂÄÉÈÊËÎÏÔÖÙÛÜÇ', 'aaaeeeeiioouuucAAAEEEEIIOOUUUC')) AS pays_n,
    upper(translate(trim(c.segment), 'àâäéèêëîïôöùûüçÀÂÄÉÈÊËÎÏÔÖÙÛÜÇ', 'aaaeeeeiioouuucAAAEEEEIIOOUUUC')) AS segment_n
  FROM bronze.clients_raw c
),
std AS (
  SELECT
    try_cast(trim(n.client_id) AS INT)                                    AS client_id,
    nullif(trim(n.client_id), '')                                         AS client_id_brut,
    nullif(trim(n.nom), '')                                               AS nom,
    coalesce(rv.ville_std, nullif(n.ville_n, ''), 'UNKNOWN')              AS ville,     -- 1.c + Q5
    coalesce(rp.pays_std, nullif(trim(n.pays), ''), 'UNKNOWN')            AS pays,      -- 1.b + Q4
    CASE WHEN n.segment_n IN ('VIP', 'PREMIUM', 'STANDARD') THEN n.segment_n END AS segment_connu,
    nullif(lower(trim(n.email)), '')                                      AS email,
    CASE WHEN trim(n.date_inscription) RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
         THEN try_to_date(trim(n.date_inscription), 'yyyy-MM-dd') END     AS date_inscription,
      (CASE WHEN nullif(trim(n.ville), '') IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(n.pays), '') IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(n.segment), '') IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(n.email), '') IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(n.date_inscription), '') IS NOT NULL THEN 1 ELSE 0 END) AS completude,
    n._ingestion_date,
    to_json(struct(n.client_id, n.nom, n.ville, n.pays, n.segment, n.email, n.date_inscription, n._source_file)) AS donnees_brutes
  FROM n
  LEFT JOIN silver.ref_ville rv ON rv.valeur_source = n.ville_n
  LEFT JOIN silver.ref_pays  rp ON rp.valeur_source = n.pays_n
)
SELECT
  std.*,
  -- Q6 : segment absent -> UNKNOWN ; Q20 : sauf s'il est connu dans une autre version
  -- du MÊME client (valeur connue la plus récente).
  coalesce(
    segment_connu,
    first_value(segment_connu, true) OVER (
      PARTITION BY client_id
      ORDER BY date_inscription DESC NULLS LAST, completude DESC
      ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING),
    'UNKNOWN') AS segment
FROM std;

-- Q7 : lignes clients sans clé exploitable
CREATE OR REFRESH MATERIALIZED VIEW silver.quarantine_clients
COMMENT 'Lignes clients rejetées (client_id absent ou invalide)'
AS SELECT
  client_id_brut AS client_id,
  nom,
  CASE WHEN client_id_brut IS NULL THEN 'CLIENT_ID_ABSENT' ELSE 'CLIENT_ID_INVALIDE' END AS raison_rejet,
  donnees_brutes,
  _ingestion_date AS date_rejet
FROM clients_std
WHERE client_id IS NULL;

-- 1.a + Q2 : une ligne par client = la version la plus récente, puis la plus complète
CREATE OR REFRESH MATERIALIZED VIEW silver.clients (
  CONSTRAINT segment_valide EXPECT (segment IN ('VIP', 'PREMIUM', 'STANDARD', 'UNKNOWN')) ON VIOLATION FAIL UPDATE
)
COMMENT 'Clients dédoublonnés et standardisés (état actuel)'
AS SELECT client_id, nom, ville, pays, segment, email, date_inscription
FROM clients_std
WHERE client_id IS NOT NULL
QUALIFY row_number() OVER (
  PARTITION BY client_id ORDER BY date_inscription DESC NULLS LAST, completude DESC) = 1;

-- 4. SCD Type 2 : une ligne par version ; intervalle de validité [date_debut, date_fin[
--    (Q15 : dates du fichier ; Q19 : version courante -> date_fin = 9999-12-31).
--    Une nouvelle version n'est créée que si nom / ville / pays / segment changent :
--    client 1 (SFAX/TN puis Sfax/Tunisia) garde 1 ligne, client 2 (London -> Paris) en a 2.
--    client_key déterministe (client_id * 100 + n° de version) : stable d'une exécution à l'autre.
CREATE OR REFRESH MATERIALIZED VIEW silver.dim_clients_scd2 (
  CONSTRAINT periode_valide EXPECT (date_fin > date_debut) ON VIOLATION FAIL UPDATE
)
COMMENT 'Historique SCD2 des clients'
AS WITH versions AS (
  SELECT DISTINCT client_id, nom, ville, pays, segment,
         coalesce(date_inscription, DATE'2020-01-01') AS date_effet
  FROM clients_std
  WHERE client_id IS NOT NULL
),
changements AS (
  SELECT *,
         lag(struct(nom, ville, pays, segment)) OVER (PARTITION BY client_id ORDER BY date_effet) AS precedent
  FROM versions
),
retenues AS (
  SELECT * FROM changements
  WHERE precedent IS NULL OR NOT (precedent <=> struct(nom, ville, pays, segment))
)
SELECT
  client_id * 100 + row_number() OVER (PARTITION BY client_id ORDER BY date_effet) AS client_key,
  client_id, nom, ville, pays, segment,
  date_effet AS date_debut,
  coalesce(lead(date_effet) OVER (PARTITION BY client_id ORDER BY date_effet), DATE'9999-12-31') AS date_fin,
  lead(date_effet) OVER (PARTITION BY client_id ORDER BY date_effet) IS NULL AS is_current
FROM retenues;
