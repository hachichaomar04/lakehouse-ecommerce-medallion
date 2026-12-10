-- =====================================================================================
-- SILVER : ventes (batch + flux web) -> contrôles qualité -> ventes valides / quarantaine
-- =====================================================================================

-- 1. Union des deux sources Bronze (lecture batch, donc l'union est sans risque)
--    + dédoublonnage (Q2 : la ligne la plus complète gagne, puis la plus récente).
CREATE TEMPORARY VIEW ventes_dedup AS
WITH src AS (
  SELECT vente_id, client_id, produit_id, date, quantite, montant, devise,
         'BATCH' AS source, _ingestion_date, _source_file
  FROM bronze.ventes_raw
  UNION ALL
  SELECT vente_id, client_id, produit_id, date, quantite, montant, devise,
         'WEB' AS source, _ingestion_date, _source_file
  FROM bronze.ventes_stream_raw
),
scored AS (
  SELECT src.*,
      (CASE WHEN nullif(trim(client_id), '')  IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(produit_id), '') IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(date), '')       IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(quantite), '')   IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(montant), '')    IS NOT NULL THEN 1 ELSE 0 END)
    + (CASE WHEN nullif(trim(devise), '')     IS NOT NULL THEN 1 ELSE 0 END) AS completude,
    to_json(struct(vente_id, client_id, produit_id, date, quantite, montant, devise, source, _source_file)) AS donnees_brutes
  FROM src
)
SELECT
  coalesce(nullif(trim(vente_id), ''), concat('SANS_ID_', md5(donnees_brutes))) AS vente_id_brut,
  try_cast(trim(vente_id) AS INT)                                  AS vente_id,
  try_cast(trim(client_id) AS INT)                                 AS client_id,
  try_cast(trim(produit_id) AS INT)                                AS produit_id,
  CASE WHEN trim(date) RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}'
       THEN try_to_date(left(trim(date), 10), 'yyyy-MM-dd') END    AS date_vente,
  try_cast(trim(quantite) AS INT)                                  AS quantite,
  try_cast(trim(montant) AS DECIMAL(14, 2))                        AS montant,
  coalesce(upper(trim(devise)), '')                                AS devise_brute,
  completude = 0                                                   AS ligne_vide,
  source, _ingestion_date, donnees_brutes
FROM scored
QUALIFY row_number() OVER (
  PARTITION BY coalesce(nullif(trim(vente_id), ''), md5(donnees_brutes))
  ORDER BY completude DESC, _ingestion_date DESC) = 1;

-- 2. Évaluation : version du client à la date de la vente (Q16), devise (Q3), taux, règles.
--    Les EXPECT (avertissement) publient le nombre de violations par règle dans l'onglet
--    "Data quality" du pipeline, sans bloquer.
CREATE OR REFRESH PRIVATE MATERIALIZED VIEW ventes_evaluees (
  CONSTRAINT ligne_non_vide     EXPECT (NOT ligne_vide),
  CONSTRAINT montant_valide     EXPECT (ligne_vide OR NOT (montant <= 0 AND quantite > 0)),
  CONSTRAINT date_valide        EXPECT (ligne_vide OR date_vente IS NOT NULL),
  CONSTRAINT client_connu       EXPECT (ligne_vide OR client_existe),
  CONSTRAINT produit_connu      EXPECT (ligne_vide OR produit_existe)
)
AS WITH enrich AS (
  SELECT
    v.*,
    cl.client_id IS NOT NULL                                   AS client_existe,
    pr.produit_id IS NOT NULL                                  AS produit_existe,
    coalesce(h.pays, cur.pays)                                 AS pays_client,
    coalesce(rd.devise_std,
             CASE WHEN v.devise_brute = '' THEN                -- Q3 : devise selon le pays du client
                  CASE coalesce(h.pays, cur.pays) WHEN 'Tunisia' THEN 'TND'
                                                   WHEN 'France'  THEN 'EUR'
                                                   ELSE 'USD' END
             END)                                              AS devise,
    v.devise_brute = ''                                        AS devise_imputee
  FROM ventes_dedup v
  LEFT JOIN silver.ref_devise rd       ON rd.valeur_source = v.devise_brute
  LEFT JOIN silver.clients cl          ON cl.client_id = v.client_id
  LEFT JOIN silver.produits pr         ON pr.produit_id = v.produit_id
  LEFT JOIN silver.dim_clients_scd2 h  ON h.client_id = v.client_id
                                      AND v.date_vente >= h.date_debut AND v.date_vente < h.date_fin
  LEFT JOIN silver.dim_clients_scd2 cur ON cur.client_id = v.client_id AND cur.is_current
)
SELECT
  e.*,
  tx.taux_vers_tnd,
  eur.taux_vers_tnd AS taux_eur,
  CASE WHEN e.ligne_vide THEN 'LIGNE_VIDE'                                         -- Q1
       ELSE nullif(concat_ws(' | ',                                                -- Q10
         CASE WHEN e.vente_id IS NULL THEN 'VENTE_ID_INVALIDE' END,
         CASE WHEN e.quantite IS NULL OR e.quantite = 0 OR e.montant IS NULL THEN 'FORMAT_INVALIDE' END,
         CASE WHEN e.montant <= 0 AND e.quantite > 0 THEN 'MONTANT_INVALIDE' END,  -- 3.a
         CASE WHEN e.date_vente IS NULL THEN 'DATE_INVALIDE' END,                  -- 3.b
         CASE WHEN NOT e.client_existe THEN 'CLIENT_INCONNU' END,                  -- 3.c
         CASE WHEN NOT e.produit_existe THEN 'PRODUIT_INCONNU' END,                -- 3.d
         CASE WHEN e.devise IS NULL THEN 'DEVISE_INCONNUE' END,
         CASE WHEN e.date_vente IS NOT NULL AND e.devise IS NOT NULL
               AND (tx.taux_vers_tnd IS NULL OR eur.taux_vers_tnd IS NULL) THEN 'TAUX_ABSENT' END
       ), '')
  END AS raison_rejet
FROM enrich e
LEFT JOIN silver.taux_change tx  ON tx.date  = e.date_vente AND tx.devise  = e.devise
LEFT JOIN silver.taux_change eur ON eur.date = e.date_vente AND eur.devise = 'EUR';

-- 3. Ventes valides : conversion TND / EUR, retours en négatif (1.e, 1.f, Q11, Q12)
CREATE OR REFRESH MATERIALIZED VIEW silver.ventes (
  CONSTRAINT montant_tnd_calcule EXPECT (montant_tnd IS NOT NULL AND montant_eur IS NOT NULL) ON VIOLATION FAIL UPDATE,
  CONSTRAINT type_vente_valide   EXPECT (type_vente IN ('VENTE', 'RETOUR'))                     ON VIOLATION FAIL UPDATE
)
COMMENT 'Ventes valides (batch + web), montants en TND et EUR, retours négatifs'
AS SELECT
  vente_id, client_id, produit_id, date_vente, quantite,
  abs(montant)                                                                AS montant_origine,
  devise, devise_imputee, taux_vers_tnd,
  -- signe entier (pas sign() qui renvoie un DOUBLE) pour rester en arithmétique décimale exacte
  CAST(round((CASE WHEN quantite < 0 THEN -1 ELSE 1 END) * abs(montant) * taux_vers_tnd, 2) AS DECIMAL(14, 2))            AS montant_tnd,
  CAST(round((CASE WHEN quantite < 0 THEN -1 ELSE 1 END) * abs(montant) * taux_vers_tnd / taux_eur, 2) AS DECIMAL(14, 2)) AS montant_eur,
  CASE WHEN quantite < 0 THEN 'RETOUR' ELSE 'VENTE' END                       AS type_vente,
  source,
  _ingestion_date
FROM ventes_evaluees
WHERE raison_rejet IS NULL;

-- 4. Quarantaine (Partie 3.2 / 3.3) : une ligne par vente, raisons concaténées
CREATE OR REFRESH MATERIALIZED VIEW silver.quarantine
COMMENT 'Ventes rejetées avec la raison du rejet et la ligne brute complète'
AS SELECT
  vente_id_brut   AS vente_id,
  raison_rejet,
  _ingestion_date AS date_rejet,
  source,
  donnees_brutes
FROM ventes_evaluees
WHERE raison_rejet IS NOT NULL;

-- 5. Indicateurs qualité (lus par le contrôle qualité du job, Q9 / Q25)
--    taux = lignes en quarantaine / lignes brutes Bronze (batch + flux)
CREATE OR REFRESH MATERIALIZED VIEW silver.qualite
COMMENT 'Indicateurs qualité de la dernière exécution'
AS WITH b AS (
  SELECT (SELECT count(*) FROM bronze.ventes_raw) + (SELECT count(*) FROM bronze.ventes_stream_raw) AS lignes_bronze
),
d AS (SELECT count(*) AS lignes_dedup FROM ventes_dedup),
s AS (SELECT count(*) AS ventes_silver, count_if(devise_imputee) AS devises_imputees FROM silver.ventes),
q AS (SELECT count(*) AS lignes_quarantaine FROM silver.quarantine),
r AS (
  SELECT map_from_entries(collect_list(struct(raison, nb))) AS detail_rejets
  FROM (
    SELECT raison, count(*) AS nb
    FROM silver.quarantine
    LATERAL VIEW explode(split(raison_rejet, ' \\| ')) x AS raison
    GROUP BY raison
  )
)
SELECT
  current_timestamp()                                                        AS calcule_le,
  b.lignes_bronze,
  b.lignes_bronze - d.lignes_dedup                                           AS doublons_supprimes,
  s.ventes_silver,
  q.lignes_quarantaine,
  CAST(round(100 * q.lignes_quarantaine / b.lignes_bronze, 2) AS DECIMAL(5, 2)) AS taux_quarantaine_pct,
  s.devises_imputees,
  r.detail_rejets
FROM b, d, s, q, r;
