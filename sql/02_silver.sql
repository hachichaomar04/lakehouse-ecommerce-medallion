-- =====================================================================================
-- 02_silver.sql - PARTIE 3 : Silver = nettoyage + qualité + SCD Type 2 + dimension temps
--
-- Chaque règle applique une décision de docs/DECISIONS.md (référence Qxx en commentaire).
--
-- Exécution (depuis la RACINE du projet) :
--     psql -h localhost -U postgres -d vente_dw -f sql/02_silver.sql
--
-- Stratégie de chargement :
--   - Référentiels (clients, produits, taux, dim_temps) : rechargement complet (instantanés).
--   - dim_clients_scd2 : incrémental via la procédure SCD2, jamais vidée (historique conservé).
--   - ventes : incrémental, INSERT ... ON CONFLICT DO NOTHING (Q14).
--   - quarantaine : réévaluée à chaque exécution ; une vente devenue valide (référentiel
--     complété) en sort automatiquement et entre dans silver.ventes.
-- Tout le script est une seule transaction : en cas d'erreur, Silver reste inchangé.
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
-- 0. Fonctions de conversion sûres : une valeur invalide donne NULL au lieu d'une erreur
-- =====================================================================================
CREATE OR REPLACE FUNCTION silver.to_date_iso(t TEXT) RETURNS DATE
LANGUAGE sql STABLE AS $$
    -- Format ISO exigé (AAAA-MM-JJ, suivi éventuellement d'une heure). '2023-13-45' -> NULL
    SELECT CASE WHEN left(btrim(t), 10) ~ '^\d{4}-\d{2}-\d{2}$'
                 AND pg_input_is_valid(left(btrim(t), 10), 'date')
                THEN left(btrim(t), 10)::date END
$$;

CREATE OR REPLACE FUNCTION silver.to_num(t TEXT) RETURNS NUMERIC
LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN pg_input_is_valid(btrim(t), 'numeric') THEN btrim(t)::numeric END
$$;

CREATE OR REPLACE FUNCTION silver.to_int(t TEXT) RETURNS INT
LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN pg_input_is_valid(btrim(t), 'integer') THEN btrim(t)::int END
$$;

-- Clé de rapprochement : majuscules, sans espaces au bord, sans accents (VÊTEMENTS = VETEMENTS)
CREATE OR REPLACE FUNCTION silver.norm(t TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
    SELECT upper(translate(btrim(t), 'àâäéèêëîïôöùûüçÀÂÄÉÈÊËÎÏÔÖÙÛÜÇ', 'aaaeeeeiioouuucAAAEEEEIIOOUUUC'))
$$;

-- =====================================================================================
-- 1. Tables de correspondance (règles pilotées par les données, pas codées en dur)
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.ref_pays (
    valeur_source TEXT PRIMARY KEY,           -- valeur normalisée par silver.norm()
    pays_std      TEXT NOT NULL
);
INSERT INTO silver.ref_pays VALUES                                       -- 1.b + Q4
    ('USA', 'USA'), ('US', 'USA'), ('UNITED STATES', 'USA'), ('ETATS-UNIS', 'USA'),
    ('TUNISIA', 'Tunisia'), ('TUNISIE', 'Tunisia'), ('TN', 'Tunisia'),
    ('MOROCCO', 'Morocco'), ('MAROC', 'Morocco'),
    ('UK', 'United Kingdom'), ('UNITED KINGDOM', 'United Kingdom'),
    ('FRANCE', 'France')
ON CONFLICT (valeur_source) DO UPDATE SET pays_std = EXCLUDED.pays_std;

CREATE TABLE IF NOT EXISTS silver.ref_ville (
    valeur_source TEXT PRIMARY KEY,
    ville_std     TEXT NOT NULL
);
INSERT INTO silver.ref_ville VALUES                                      -- 1.c + Q5
    ('TUNISS', 'TUNIS'), ('NY', 'NEW YORK'), ('NEW-YORK', 'NEW YORK'), ('CASA', 'CASABLANCA')
ON CONFLICT (valeur_source) DO UPDATE SET ville_std = EXCLUDED.ville_std;

CREATE TABLE IF NOT EXISTS silver.ref_devise (
    valeur_source TEXT PRIMARY KEY,
    devise_std    TEXT NOT NULL
);
INSERT INTO silver.ref_devise VALUES                                     -- 1.e
    ('EUR', 'EUR'), ('€', 'EUR'), ('USD', 'USD'), ('$', 'USD'), ('TND', 'TND'), ('DT', 'TND')
ON CONFLICT (valeur_source) DO UPDATE SET devise_std = EXCLUDED.devise_std;

CREATE TABLE IF NOT EXISTS silver.ref_ramadan (
    annee      INT PRIMARY KEY,
    date_debut DATE NOT NULL,
    date_fin   DATE NOT NULL,
    remarque   TEXT,
    CHECK (date_fin >= date_debut)
);
TRUNCATE silver.ref_ramadan;
\copy silver.ref_ramadan (annee, date_debut, date_fin, remarque) FROM 'data/ref/ramadan.csv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')

-- =====================================================================================
-- 2. CLIENTS : standardisation, dédoublonnage, quarantaine des lignes sans clé
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.clients (
    client_id        INT PRIMARY KEY,
    nom              TEXT,
    ville            TEXT NOT NULL,
    pays             TEXT NOT NULL,
    segment          TEXT NOT NULL CHECK (segment IN ('VIP', 'PREMIUM', 'STANDARD', 'UNKNOWN')),
    email            TEXT,
    date_inscription DATE,
    _batch_id        INT
);

CREATE TABLE IF NOT EXISTS silver.quarantine_clients (                   -- Q7
    client_id      TEXT,
    nom            TEXT,
    raison_rejet   TEXT NOT NULL,
    donnees_brutes JSONB,
    _batch_id      INT,
    date_rejet     TIMESTAMP NOT NULL DEFAULT NOW()
);

CREATE TEMP TABLE tmp_clients ON COMMIT DROP AS
SELECT
    silver.to_int(c.client_id)                                              AS client_id,
    NULLIF(btrim(c.client_id), '')                                          AS client_id_brut,
    NULLIF(btrim(c.nom), '')                                                AS nom,
    COALESCE(rv.ville_std, NULLIF(silver.norm(c.ville), ''), 'UNKNOWN')     AS ville,   -- 1.c + Q5
    COALESCE(rp.pays_std, NULLIF(btrim(c.pays), ''), 'UNKNOWN')             AS pays,    -- 1.b + Q4
    CASE WHEN silver.norm(c.segment) IN ('VIP', 'PREMIUM', 'STANDARD')
         THEN silver.norm(c.segment) ELSE 'UNKNOWN' END                     AS segment, -- Q6
    NULLIF(lower(btrim(c.email)), '')                                       AS email,
    silver.to_date_iso(c.date_inscription)                                  AS date_inscription,
    num_nonnulls(NULLIF(c.ville, ''), NULLIF(c.pays, ''), NULLIF(c.segment, ''),
                 NULLIF(c.email, ''), NULLIF(c.date_inscription, ''))       AS completude,
    c._batch_id,
    to_jsonb(c) - '_ingestion_date'                                         AS donnees_brutes
FROM bronze.clients_raw c
LEFT JOIN silver.ref_ville rv ON rv.valeur_source = silver.norm(c.ville)
LEFT JOIN silver.ref_pays  rp ON rp.valeur_source = silver.norm(c.pays);

TRUNCATE silver.clients, silver.quarantine_clients;

INSERT INTO silver.quarantine_clients (client_id, nom, raison_rejet, donnees_brutes, _batch_id)
SELECT client_id_brut, nom,
       CASE WHEN client_id_brut IS NULL THEN 'CLIENT_ID_ABSENT' ELSE 'CLIENT_ID_INVALIDE' END,
       donnees_brutes, _batch_id
FROM tmp_clients
WHERE client_id IS NULL;

-- Q20 : segment absent dans une version, mais connu dans une autre version du MÊME client
-- -> on reprend ce segment (la plus récente valeur connue). Ce n'est pas une imputation
-- entre clients (rejetée en Q6) : l'information existe déjà pour ce client.
UPDATE tmp_clients t
SET segment = k.segment
FROM (
    SELECT DISTINCT ON (client_id) client_id, segment
    FROM tmp_clients
    WHERE client_id IS NOT NULL AND segment <> 'UNKNOWN'
    ORDER BY client_id, date_inscription DESC NULLS LAST, completude DESC
) k
WHERE t.client_id = k.client_id
  AND t.segment = 'UNKNOWN';

-- 1.a + Q2 : une ligne par client = la version la plus récente, puis la plus complète
INSERT INTO silver.clients (client_id, nom, ville, pays, segment, email, date_inscription, _batch_id)
SELECT DISTINCT ON (client_id)
       client_id, nom, ville, pays, segment, email, date_inscription, _batch_id
FROM tmp_clients
WHERE client_id IS NOT NULL
ORDER BY client_id, date_inscription DESC NULLS LAST, completude DESC;

-- =====================================================================================
-- 3. DIM_CLIENTS_SCD2 (Q15) : historisation, intervalle de validité [date_debut, date_fin[
--    Version courante : date_fin = 9999-12-31 et is_current = TRUE
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.dim_clients_scd2 (
    client_key  SERIAL PRIMARY KEY,
    client_id   INT  NOT NULL,
    nom         TEXT,
    ville       TEXT NOT NULL,
    pays        TEXT NOT NULL,
    segment     TEXT NOT NULL,
    date_debut  DATE NOT NULL,
    date_fin    DATE NOT NULL DEFAULT DATE '9999-12-31',
    is_current  BOOLEAN NOT NULL DEFAULT TRUE,
    _updated_at TIMESTAMP NOT NULL DEFAULT NOW(),
    CHECK (date_fin >= date_debut)
);
-- Garantie d'intégrité : au plus UNE version courante par client
CREATE UNIQUE INDEX IF NOT EXISTS ux_dim_clients_scd2_current
    ON silver.dim_clients_scd2 (client_id) WHERE is_current;
CREATE INDEX IF NOT EXISTS ix_dim_clients_scd2_periode
    ON silver.dim_clients_scd2 (client_id, date_debut, date_fin);

-- 4.e : UPDATE de l'ancienne version (is_current = FALSE, date_fin) + INSERT de la nouvelle.
-- p_date_effet = date du changement (date_inscription de la nouvelle ligne, Q15) ;
-- par défaut la date du jour, comme le NOW() de l'énoncé.
CREATE OR REPLACE PROCEDURE silver.sp_scd2_client(
    p_client_id  INT,
    p_nom        TEXT,
    p_ville      TEXT,
    p_pays       TEXT,
    p_segment    TEXT,
    p_date_effet DATE DEFAULT CURRENT_DATE
)
LANGUAGE plpgsql AS $$
DECLARE
    v_cur silver.dim_clients_scd2%ROWTYPE;
BEGIN
    -- Version déjà connue pour cette date d'effet (courante OU historique) :
    -- correction de la donnée, pas un nouvel état -> mise à jour sur place.
    -- Ex. : segment de l'ancienne version London corrigé de UNKNOWN en PREMIUM (Q20).
    SELECT * INTO v_cur
    FROM silver.dim_clients_scd2
    WHERE client_id = p_client_id AND date_debut = p_date_effet
    FOR UPDATE;

    IF FOUND THEN
        IF (v_cur.nom, v_cur.ville, v_cur.pays, v_cur.segment)
           IS DISTINCT FROM (p_nom, p_ville, p_pays, p_segment) THEN
            UPDATE silver.dim_clients_scd2
            SET nom = p_nom, ville = p_ville, pays = p_pays, segment = p_segment, _updated_at = NOW()
            WHERE client_key = v_cur.client_key;
        END IF;
        RETURN;
    END IF;

    SELECT * INTO v_cur
    FROM silver.dim_clients_scd2
    WHERE client_id = p_client_id AND is_current
    FOR UPDATE;

    -- Nouveau client : première version
    IF NOT FOUND THEN
        INSERT INTO silver.dim_clients_scd2 (client_id, nom, ville, pays, segment, date_debut)
        VALUES (p_client_id, p_nom, p_ville, p_pays, p_segment, p_date_effet);
        RETURN;
    END IF;

    -- Aucun changement des attributs suivis : rien à faire (rend le chargement rejouable)
    IF (v_cur.nom, v_cur.ville, v_cur.pays, v_cur.segment)
       IS NOT DISTINCT FROM (p_nom, p_ville, p_pays, p_segment) THEN
        RETURN;
    END IF;

    -- Information plus ancienne que la version courante : déjà intégrée dans l'historique
    IF p_date_effet < v_cur.date_debut THEN
        RETURN;
    END IF;

    -- Vrai changement : on ferme l'ancienne version et on ouvre la nouvelle (2 lignes)
    UPDATE silver.dim_clients_scd2
    SET is_current = FALSE, date_fin = p_date_effet, _updated_at = NOW()
    WHERE client_key = v_cur.client_key;

    INSERT INTO silver.dim_clients_scd2 (client_id, nom, ville, pays, segment, date_debut)
    VALUES (p_client_id, p_nom, p_ville, p_pays, p_segment, p_date_effet);
END;
$$;

-- Application de toutes les versions connues, dans l'ordre chronologique
DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN
        SELECT DISTINCT client_id, nom, ville, pays, segment,
               COALESCE(date_inscription, DATE '2020-01-01') AS date_effet
        FROM tmp_clients
        WHERE client_id IS NOT NULL
        ORDER BY client_id, date_effet
    LOOP
        CALL silver.sp_scd2_client(r.client_id, r.nom, r.ville, r.pays, r.segment, r.date_effet);
    END LOOP;
END $$;

-- =====================================================================================
-- 4. PRODUITS : catégorie et devise standardisées
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.produits (
    produit_id    INT PRIMARY KEY,
    nom_produit   TEXT,
    categorie     TEXT NOT NULL,
    prix          NUMERIC(12, 2),
    devise        TEXT,
    stock         INT,
    stock_negatif BOOLEAN NOT NULL,
    _batch_id     INT
);
TRUNCATE silver.produits;

INSERT INTO silver.produits
SELECT DISTINCT ON (silver.to_int(p.produit_id))
       silver.to_int(p.produit_id),
       NULLIF(btrim(p.nom_produit), ''),
       COALESCE(NULLIF(silver.norm(p.categorie), ''), 'UNKNOWN'),   -- 1.d + accents (Q17)
       silver.to_num(p.prix),
       rd.devise_std,
       silver.to_int(p.stock),
       COALESCE(silver.to_int(p.stock) < 0, FALSE),                   -- signalé, pas corrigé
       p._batch_id
FROM bronze.produits_raw p
LEFT JOIN silver.ref_devise rd ON rd.valeur_source = silver.norm(p.devise)
WHERE silver.to_int(p.produit_id) IS NOT NULL
ORDER BY silver.to_int(p.produit_id), p._batch_id DESC;

-- =====================================================================================
-- 5. TAUX DE CHANGE typés
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.taux_change (
    date          DATE NOT NULL,
    devise        TEXT NOT NULL,
    taux_vers_tnd NUMERIC(10, 4) NOT NULL CHECK (taux_vers_tnd > 0),
    PRIMARY KEY (date, devise)
);
TRUNCATE silver.taux_change;

INSERT INTO silver.taux_change
SELECT DISTINCT ON (d, dev) d, dev, taux
FROM (
    SELECT silver.to_date_iso(t.date) AS d, silver.norm(t.devise) AS dev,
           silver.to_num(t.taux_vers_tnd) AS taux, t._batch_id
    FROM bronze.taux_change_raw t
) x
WHERE d IS NOT NULL AND dev <> '' AND taux > 0
ORDER BY d, dev, _batch_id DESC;

-- =====================================================================================
-- 6. VENTES (batch + flux web) : dédoublonnage, contrôles, conversion TND, quarantaine
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.ventes (
    vente_id        INT PRIMARY KEY,
    client_id       INT NOT NULL,
    produit_id      INT NOT NULL,
    date_vente      DATE NOT NULL,
    quantite        INT NOT NULL,              -- négative pour un retour
    montant_origine NUMERIC(12, 2) NOT NULL,   -- valeur absolue, dans la devise d'origine
    devise          TEXT NOT NULL,
    devise_imputee  BOOLEAN NOT NULL,          -- Q3 : devise déduite du pays du client
    taux_vers_tnd   NUMERIC(10, 4) NOT NULL,
    montant_tnd     NUMERIC(14, 2) NOT NULL,   -- négatif pour un retour (Q12)
    montant_eur     NUMERIC(14, 2) NOT NULL,
    type_vente      TEXT NOT NULL CHECK (type_vente IN ('VENTE', 'RETOUR')),
    source          TEXT NOT NULL CHECK (source IN ('BATCH', 'WEB')),
    _batch_id       INT,
    _loaded_at      TIMESTAMP NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS silver.quarantine (                           -- 2.
    vente_id            TEXT PRIMARY KEY,       -- TEXT : une clé invalide doit pouvoir être rejetée
    raison_rejet        TEXT NOT NULL,          -- Q10 : raisons concaténées « A | B »
    date_rejet          TIMESTAMP NOT NULL DEFAULT NOW(),
    date_derniere_verif TIMESTAMP NOT NULL DEFAULT NOW(),
    source              TEXT,
    _batch_id           INT,
    donnees_brutes      JSONB                   -- ligne Bronze complète, pour retraitement
);

-- 6.1 Union des deux sources + dédoublonnage (Q2 : la ligne la plus complète gagne)
CREATE TEMP TABLE tmp_ventes ON COMMIT DROP AS
WITH src AS (
    SELECT v.vente_id, v.client_id, v.produit_id, v.date, v.quantite, v.montant, v.devise,
           'BATCH' AS source, v._batch_id, to_jsonb(v) - '_ingestion_date' AS donnees_brutes
    FROM bronze.ventes_raw v
    UNION ALL
    SELECT s.vente_id, s.client_id, s.produit_id, s.date, s.quantite, s.montant, s.devise,
           'WEB', s._batch_id, to_jsonb(s) - '_ingestion_date'
    FROM bronze.ventes_stream_raw s
),
ranked AS (
    SELECT src.*,
           num_nonnulls(NULLIF(btrim(client_id), ''), NULLIF(btrim(produit_id), ''),
                        NULLIF(btrim(date), ''), NULLIF(btrim(quantite), ''),
                        NULLIF(btrim(montant), ''), NULLIF(btrim(devise), '')) AS completude,
           ROW_NUMBER() OVER (
               PARTITION BY COALESCE(NULLIF(btrim(vente_id), ''), md5(donnees_brutes::text))
               ORDER BY num_nonnulls(NULLIF(btrim(client_id), ''), NULLIF(btrim(produit_id), ''),
                                     NULLIF(btrim(date), ''), NULLIF(btrim(quantite), ''),
                                     NULLIF(btrim(montant), ''), NULLIF(btrim(devise), '')) DESC,
                        _batch_id DESC
           ) AS rn
    FROM src
)
SELECT COALESCE(NULLIF(btrim(vente_id), ''), 'SANS_ID_' || md5(donnees_brutes::text)) AS vente_id_brut,
       silver.to_int(vente_id)    AS vente_id,
       silver.to_int(client_id)   AS client_id,
       silver.to_int(produit_id)  AS produit_id,
       silver.to_date_iso(date)   AS date_vente,
       silver.to_int(quantite)    AS quantite,
       silver.to_num(montant)     AS montant,
       silver.norm(devise)        AS devise_brute,
       completude = 0             AS ligne_vide,
       source, _batch_id, donnees_brutes
FROM ranked
WHERE rn = 1;

-- 6.2 Enrichissement : version du client à la date de la vente (Q16), devise, taux
CREATE TEMP TABLE tmp_ventes_eval ON COMMIT DROP AS
WITH enrich AS (
    SELECT t.*,
           cl.pays AS pays_client,
           COALESCE(rd.devise_std,
                    CASE WHEN t.devise_brute = '' THEN                          -- Q3
                         CASE cl.pays WHEN 'Tunisia' THEN 'TND'
                                      WHEN 'France'  THEN 'EUR'
                                      ELSE 'USD' END
                    END)                                    AS devise,
           (t.devise_brute = '')                            AS devise_imputee
    FROM tmp_ventes t
    LEFT JOIN silver.ref_devise rd ON rd.valeur_source = t.devise_brute
    LEFT JOIN LATERAL (
        SELECT d.pays
        FROM silver.dim_clients_scd2 d
        WHERE d.client_id = t.client_id
        ORDER BY (t.date_vente >= d.date_debut AND t.date_vente < d.date_fin) DESC NULLS LAST,
                 d.is_current DESC
        LIMIT 1
    ) cl ON TRUE
)
SELECT e.*,
       tx.taux_vers_tnd,
       eur.taux_vers_tnd AS taux_eur,
       CASE WHEN e.ligne_vide THEN 'LIGNE_VIDE'                                 -- Q1
            ELSE NULLIF(concat_ws(' | ',                                        -- Q10
                CASE WHEN e.vente_id IS NULL THEN 'VENTE_ID_INVALIDE' END,
                CASE WHEN e.quantite IS NULL OR e.quantite = 0 OR e.montant IS NULL
                     THEN 'FORMAT_INVALIDE' END,
                CASE WHEN e.montant <= 0 AND e.quantite > 0 THEN 'MONTANT_INVALIDE' END,  -- 3.a
                CASE WHEN e.date_vente IS NULL THEN 'DATE_INVALIDE' END,                  -- 3.b
                CASE WHEN NOT EXISTS (SELECT 1 FROM silver.clients c
                                      WHERE c.client_id = e.client_id)
                     THEN 'CLIENT_INCONNU' END,                                           -- 3.c
                CASE WHEN NOT EXISTS (SELECT 1 FROM silver.produits p
                                      WHERE p.produit_id = e.produit_id)
                     THEN 'PRODUIT_INCONNU' END,                                          -- 3.d
                CASE WHEN e.devise IS NULL THEN 'DEVISE_INCONNUE' END,
                CASE WHEN e.date_vente IS NOT NULL AND e.devise IS NOT NULL
                      AND (tx.taux_vers_tnd IS NULL OR eur.taux_vers_tnd IS NULL)
                     THEN 'TAUX_ABSENT' END
            ), '')
       END AS raison_rejet
FROM enrich e
LEFT JOIN silver.taux_change tx  ON tx.date  = e.date_vente AND tx.devise  = e.devise
LEFT JOIN silver.taux_change eur ON eur.date = e.date_vente AND eur.devise = 'EUR';

-- 6.3 Ventes valides -> Silver (incrémental, Q14)
INSERT INTO silver.ventes (vente_id, client_id, produit_id, date_vente, quantite, montant_origine,
                           devise, devise_imputee, taux_vers_tnd, montant_tnd, montant_eur,
                           type_vente, source, _batch_id)
SELECT vente_id, client_id, produit_id, date_vente, quantite,
       abs(montant),                                                             -- Q11
       devise, devise_imputee, taux_vers_tnd,
       round(sign(quantite)::numeric * abs(montant) * taux_vers_tnd, 2),                  -- 1.e + Q12
       round(sign(quantite)::numeric * abs(montant) * taux_vers_tnd / taux_eur, 2),
       CASE WHEN quantite < 0 THEN 'RETOUR' ELSE 'VENTE' END,                    -- 1.f
       source, _batch_id
FROM tmp_ventes_eval
WHERE raison_rejet IS NULL
ON CONFLICT (vente_id) DO NOTHING;

-- 6.4 Ventes rejetées -> quarantaine (date du premier rejet conservée)
INSERT INTO silver.quarantine (vente_id, raison_rejet, source, _batch_id, donnees_brutes)
SELECT vente_id_brut, raison_rejet, source, _batch_id, donnees_brutes
FROM tmp_ventes_eval
WHERE raison_rejet IS NOT NULL
ON CONFLICT (vente_id) DO UPDATE
SET raison_rejet        = EXCLUDED.raison_rejet,
    date_derniere_verif = NOW(),
    source              = EXCLUDED.source,
    _batch_id           = EXCLUDED._batch_id,
    donnees_brutes      = EXCLUDED.donnees_brutes;

-- Une vente présente dans Silver n'a plus rien à faire en quarantaine
DELETE FROM silver.quarantine q
USING silver.ventes v
WHERE q.vente_id = v.vente_id::text;

-- =====================================================================================
-- 7. DIM_TEMPS 2020 -> 2026 (5.)
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.dim_temps (
    date_key         INT PRIMARY KEY,          -- AAAAMMJJ
    date             DATE NOT NULL UNIQUE,
    annee            SMALLINT NOT NULL,
    trimestre        SMALLINT NOT NULL,
    mois             SMALLINT NOT NULL,
    nom_mois         TEXT NOT NULL,
    jour_semaine     TEXT NOT NULL,
    num_jour_semaine SMALLINT NOT NULL,        -- 1 = lundi ... 7 = dimanche (tri dans Power BI)
    is_weekend       BOOLEAN NOT NULL,
    is_ramadan       BOOLEAN NOT NULL
);
TRUNCATE silver.dim_temps;

INSERT INTO silver.dim_temps
SELECT to_char(d, 'YYYYMMDD')::int,
       d,
       extract(year FROM d),
       extract(quarter FROM d),
       extract(month FROM d),
       (ARRAY['Janvier', 'Février', 'Mars', 'Avril', 'Mai', 'Juin', 'Juillet', 'Août',
              'Septembre', 'Octobre', 'Novembre', 'Décembre'])[extract(month FROM d)],
       (ARRAY['Lundi', 'Mardi', 'Mercredi', 'Jeudi', 'Vendredi', 'Samedi', 'Dimanche'])[extract(isodow FROM d)],
       extract(isodow FROM d),
       extract(isodow FROM d) IN (6, 7),
       EXISTS (SELECT 1 FROM silver.ref_ramadan r WHERE d BETWEEN r.date_debut AND r.date_fin)
FROM generate_series(DATE '2020-01-01', DATE '2026-12-31', INTERVAL '1 day') AS g(ts)
CROSS JOIN LATERAL (SELECT g.ts::date AS d) x;

-- =====================================================================================
-- 8. Indicateurs qualité de l'exécution (lus par run_pipeline pour le seuil, Q9)
--    taux_quarantaine = lignes en quarantaine / lignes brutes Bronze (batch + flux)
-- =====================================================================================
CREATE TABLE IF NOT EXISTS silver.qualite_run (
    run_id               SERIAL PRIMARY KEY,
    run_at               TIMESTAMP NOT NULL DEFAULT NOW(),
    lignes_bronze        INT NOT NULL,
    doublons_supprimes   INT NOT NULL,
    ventes_silver        INT NOT NULL,
    lignes_quarantaine   INT NOT NULL,
    taux_quarantaine_pct NUMERIC(5, 2) NOT NULL,
    devises_imputees     INT NOT NULL,
    detail_rejets        JSONB
);

INSERT INTO silver.qualite_run (lignes_bronze, doublons_supprimes, ventes_silver, lignes_quarantaine,
                                taux_quarantaine_pct, devises_imputees, detail_rejets)
SELECT b.n,
       b.n - (SELECT count(*) FROM tmp_ventes),
       (SELECT count(*) FROM silver.ventes),
       q.n,
       round(100.0 * q.n / NULLIF(b.n, 0), 2),
       (SELECT count(*) FROM silver.ventes WHERE devise_imputee),
       (SELECT jsonb_object_agg(raison, nb ORDER BY nb DESC)
        FROM (SELECT raison, count(*) AS nb
              FROM silver.quarantine, regexp_split_to_table(raison_rejet, ' \| ') AS raison
              GROUP BY raison) r)
FROM (SELECT (SELECT count(*) FROM bronze.ventes_raw) + (SELECT count(*) FROM bronze.ventes_stream_raw) AS n) b,
     (SELECT count(*) AS n FROM silver.quarantine) q;

COMMIT;

-- =====================================================================================
-- Rapport d'exécution
-- =====================================================================================
\echo '=== Silver : volumes ==='
SELECT 'clients'            AS table_silver, count(*) AS lignes FROM silver.clients
UNION ALL SELECT 'quarantine_clients', count(*) FROM silver.quarantine_clients
UNION ALL SELECT 'dim_clients_scd2',   count(*) FROM silver.dim_clients_scd2
UNION ALL SELECT 'produits',           count(*) FROM silver.produits
UNION ALL SELECT 'taux_change',        count(*) FROM silver.taux_change
UNION ALL SELECT 'ventes',             count(*) FROM silver.ventes
UNION ALL SELECT 'quarantine',         count(*) FROM silver.quarantine
UNION ALL SELECT 'dim_temps',          count(*) FROM silver.dim_temps;

\echo '=== Qualité de la dernière exécution ==='
SELECT run_id, lignes_bronze, doublons_supprimes, ventes_silver, lignes_quarantaine,
       taux_quarantaine_pct, devises_imputees, detail_rejets
FROM silver.qualite_run ORDER BY run_id DESC LIMIT 1;

\echo '=== SCD2 : clients historisés ==='
SELECT client_key, client_id, ville, pays, segment, date_debut, date_fin, is_current
FROM silver.dim_clients_scd2
WHERE client_id IN (SELECT client_id FROM silver.dim_clients_scd2 GROUP BY client_id HAVING count(*) > 1)
ORDER BY client_id, date_debut;
