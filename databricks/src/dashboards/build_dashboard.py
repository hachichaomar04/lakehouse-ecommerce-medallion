# Génère tp2_ventes.lvdash.json (datasets, mesures, widgets, thème) - usage : python build_dashboard.py tp2_ventes.lvdash.json
import json, sys

OUT = sys.argv[1]

def ql(sql):
    # Les requêtes doivent rester en ASCII : les accents y sont altérés au déploiement.
    assert sql.isascii(), "caractere non ASCII dans une requete de dataset"
    return [l + "\n" for l in sql.strip().split("\n")]

datasets = [
    {
        "name": "ds_ventes",
        "displayName": "Ventes (étoile dénormalisée)",
        "queryLines": ql("""
SELECT f.vente_id, f.montant_tnd, f.montant_eur, f.quantite, f.type_vente, f.source,
       CASE WHEN f.type_vente = 'RETOUR' THEN 1 ELSE 0 END AS est_retour,
       CASE WHEN f.type_vente = 'RETOUR' THEN -f.montant_tnd ELSE 0 END AS montant_retourne,
       t.date, CAST(t.annee AS STRING) AS annee, t.is_ramadan,
       c.nom AS client, c.pays, c.ville, c.segment,
       p.nom_produit, p.categorie
FROM fact_ventes f
JOIN dim_temps t    ON t.date_key = f.date_key
JOIN dim_clients c  ON c.client_key = f.client_key
JOIN dim_produits p ON p.produit_key = f.produit_key
"""),
        "columns": [
            {"displayName": "CA Total", "description": "Somme des montants en TND, nette des retours",
             "expression": "SUM(`montant_tnd`)"},
            {"displayName": "Panier Moyen", "description": "CA Total / nombre de lignes de vente",
             "expression": "SUM(`montant_tnd`) / COUNT(`vente_id`)"},
            {"displayName": "Taux Retour", "description": "Part des lignes de type RETOUR",
             "expression": "SUM(`est_retour`) * 1.0 / COUNT(`vente_id`)"},
            {"displayName": "Nb Retours", "description": "Nombre de lignes de retour",
             "expression": "SUM(`est_retour`)"},
            {"displayName": "Montant Retourne", "description": "Montant des retours en TND (positif)",
             "expression": "SUM(`montant_retourne`)"},
        ],
    },
    {
        "name": "ds_annuel",
        "displayName": "CA par année et croissance",
        "queryLines": ql("""
WITH a AS (
  SELECT t.annee, SUM(f.montant_tnd) AS ca
  FROM fact_ventes f JOIN dim_temps t ON t.date_key = f.date_key
  GROUP BY t.annee
)
, g AS (
  SELECT annee, ca, LAG(ca) OVER (ORDER BY annee) AS ca_prec FROM a
)
SELECT CAST(annee AS STRING) AS annee, ca,
       coalesce(translate(format_number(ca_prec, 2), ',.', ' ,'), '\\u2014') AS ca_annee_precedente,
       coalesce(concat(translate(format_number(100 * (ca - ca_prec) / ca_prec, 2), ',.', ' ,'), ' %'), '\\u2014') AS croissance
FROM g
ORDER BY annee
"""),
    },
    {
        "name": "ds_croissance",
        "displayName": "Croissance de la dernière année",
        "queryLines": ql("""
WITH a AS (
  SELECT t.annee, SUM(f.montant_tnd) AS ca
  FROM fact_ventes f JOIN dim_temps t ON t.date_key = f.date_key
  GROUP BY t.annee
),
g AS (
  SELECT annee, ca, (ca - LAG(ca) OVER (ORDER BY annee)) / LAG(ca) OVER (ORDER BY annee) AS croissance
  FROM a
)
SELECT annee, croissance FROM g QUALIFY annee = MAX(annee) OVER ()
"""),
    },
    {
        "name": "ds_cumul",
        "displayName": "CA mensuel cumulé",
        "queryLines": ql("""
SELECT DATE_TRUNC('MONTH', t.date) AS mois,
       SUM(f.montant_tnd) AS ca_mois,
       SUM(SUM(f.montant_tnd)) OVER (ORDER BY DATE_TRUNC('MONTH', t.date)) AS ca_cumule
FROM fact_ventes f JOIN dim_temps t ON t.date_key = f.date_key
GROUP BY DATE_TRUNC('MONTH', t.date)
ORDER BY mois
"""),
    },
    {
        "name": "ds_top_clients",
        "displayName": "Top 5 clients (RANK sur le CA)",
        "queryLines": ql("""
WITH ca AS (
  SELECT c.client_id, SUM(f.montant_tnd) AS ca, COUNT(*) AS nb_achats
  FROM fact_ventes f JOIN dim_clients c ON c.client_key = f.client_key
  GROUP BY c.client_id
)
SELECT RANK() OVER (ORDER BY ca.ca DESC) AS rang, cur.nom AS client, cur.pays, cur.ville, cur.segment,
       ca.ca, ca.nb_achats
FROM ca JOIN dim_clients_current cur ON cur.client_id = ca.client_id
QUALIFY rang <= 5
ORDER BY rang
"""),
    },
    {
        "name": "ds_retours_produits",
        "displayName": "Produits les plus retournés",
        "queryLines": ql("""
SELECT p.nom_produit, p.categorie,
       count_if(f.type_vente = 'RETOUR') AS nb_retours,
       -SUM(CASE WHEN f.type_vente = 'RETOUR' THEN f.quantite ELSE 0 END) AS qte_retournee,
       COUNT(*) AS nb_lignes,
       count_if(f.type_vente = 'RETOUR') / COUNT(*) AS taux_retour
FROM fact_ventes f JOIN dim_produits p ON p.produit_key = f.produit_key
GROUP BY p.nom_produit, p.categorie
ORDER BY nb_retours DESC, qte_retournee DESC
LIMIT 10
"""),
    },
]

TND = {"type": "number-plain", "abbreviation": "compact", "decimalPlaces": {"type": "max", "places": 2}}
PCT = {"type": "number-percent", "decimalPlaces": {"type": "max", "places": 2}}
MONEY_TABLE = {"type": "number", "decimalPlaces": {"type": "exact", "places": 2}}
TND_EXACT = {"type": "number-plain", "decimalPlaces": {"type": "exact", "places": 2}}

def pos(x, y, w, h):
    return {"x": x, "y": y, "width": w, "height": h}

def text(name, lines, p):
    return {"widget": {"name": name, "multilineTextboxSpec": {"lines": lines}}, "position": p}

def measure_field(m):
    return {"name": f"measure({m})", "expression": f"MEASURE(`{m}`)"}

def counter(name, title, ds, field, fmt, p, template=None, disagg=False):
    value = {"fieldName": field["name"], "displayName": title, "format": fmt}
    if template:
        value["formatTemplate"] = template
    return {"widget": {
        "name": name,
        "queries": [{"name": "main_query", "query": {"datasetName": ds, "fields": [field], "disaggregated": disagg}}],
        "spec": {"version": 2, "widgetType": "counter", "encodings": {"value": value},
                 "frame": {"title": title, "showTitle": True}}},
        "position": p}

def bar_measure(name, title, dim, dim_label, m, m_label, fmt, p, horizontal=False, color=None, desc=None):
    fields = [{"name": dim, "expression": f"`{dim}`"}, measure_field(m)]
    if color:
        fields.append({"name": color, "expression": f"`{color}`"})
    cat = {"fieldName": dim, "displayName": dim_label,
           "scale": {"type": "categorical", "sort": {"by": "x-reversed" if horizontal else "y-reversed"}}}
    val = {"fieldName": f"measure({m})", "displayName": m_label, "scale": {"type": "quantitative"}, "format": fmt}
    enc = {"x": val, "y": cat} if horizontal else {"x": cat, "y": val}
    if color:
        enc["color"] = {"fieldName": color, "displayName": color.capitalize(), "scale": {"type": "categorical"}}
    frame = {"title": title, "showTitle": True}
    if desc:
        frame.update({"description": desc, "showDescription": True})
    return {"widget": {
        "name": name,
        "queries": [{"name": "main_query", "query": {"datasetName": "ds_ventes", "fields": fields, "disaggregated": False}}],
        "spec": {"version": 3, "widgetType": "bar", "encodings": enc, "frame": frame}},
        "position": p}

def table(name, title, ds, cols, p, desc=None):
    fields = [{"name": c[0], "expression": f"`{c[0]}`"} for c in cols]
    columns = []
    for c in cols:
        col = {"fieldName": c[0], "displayName": c[1]}
        if len(c) > 2:
            col["format"] = c[2]
        columns.append(col)
    frame = {"title": title, "showTitle": True}
    if desc:
        frame.update({"description": desc, "showDescription": True})
    return {"widget": {
        "name": name,
        "queries": [{"name": "main_query", "query": {"datasetName": ds, "fields": fields, "disaggregated": True}}],
        "spec": {"version": 2, "widgetType": "table", "encodings": {"columns": columns}, "frame": frame}},
        "position": p}

# ------------------------------------------------------------------ page 1 : ventes
p1 = [
    text("titre-ventes", ["# Analyse des ventes e-commerce\n"], pos(0, 0, 12, 1)),
    text("sous-titre-ventes", [
        "Modèle en étoile `tp2_vente_dw.gold` alimenté par le pipeline Medallion (Bronze → Silver → Gold). "
        "Montants en **TND**, nets des retours. Filtres (année, pays, catégorie, segment) dans le panneau de filtres.\n"],
        pos(0, 1, 12, 1)),
    counter("kpi-ca", "CA Total", "ds_ventes", measure_field("CA Total"), TND, pos(0, 2, 3, 3), "{{ @formatted }} TND"),
    counter("kpi-panier", "Panier Moyen", "ds_ventes", measure_field("Panier Moyen"), TND_EXACT, pos(3, 2, 3, 3), "{{ @formatted }} TND"),
    counter("kpi-retour", "Taux de Retour", "ds_ventes", measure_field("Taux Retour"), PCT, pos(6, 2, 3, 3)),
    counter("kpi-croissance", "Croissance % (dernière année vs précédente)", "ds_croissance",
            {"name": "croissance", "expression": "`croissance`"}, PCT, pos(9, 2, 3, 3), disagg=True),
    bar_measure("ca-pays", "CA par pays", "pays", "Pays", "CA Total", "CA (TND)", TND, pos(0, 5, 6, 6),
                desc="Pays du client au moment de la vente (dimension SCD2)."),
    bar_measure("ca-ville", "CA par ville", "ville", "Ville", "CA Total", "CA (TND)", TND, pos(6, 5, 6, 6),
                horizontal=True, color="pays"),
    bar_measure("ca-categorie", "CA par catégorie de produit", "categorie", "Catégorie", "CA Total", "CA (TND)", TND,
                pos(0, 11, 6, 6)),
    {"widget": {
        "name": "ca-mensuel",
        "queries": [{"name": "main_query", "query": {"datasetName": "ds_ventes", "fields": [
            {"name": "monthly(date)", "expression": "DATE_TRUNC(\"MONTH\", `date`)"},
            measure_field("CA Total")], "disaggregated": False}}],
        "spec": {"version": 3, "widgetType": "line", "encodings": {
            "x": {"fieldName": "monthly(date)", "displayName": "Mois", "scale": {"type": "temporal"}},
            "y": {"fieldName": "measure(CA Total)", "displayName": "CA (TND)", "scale": {"type": "quantitative"}, "format": TND}},
            "annotations": [{
                "type": "vertical-line",
                "encodings": {
                    "x": {"dataValue": "2024-12-01T00:00:00.000", "dataType": "DATETIME"},
                    "label": {"value": "Déc. 2024 partiel"},
                    "color": {"value": {"hex": "#D55E00"}}}}],
            "frame": {"title": "CA mensuel", "showTitle": True,
                      "description": "Décembre 2024 est incomplet : les données s'arrêtent le 21/12/2024.",
                      "showDescription": True}}},
     "position": pos(6, 11, 6, 6)},
    {"widget": {
        "name": "ca-cumule",
        "queries": [{"name": "main_query", "query": {"datasetName": "ds_cumul", "fields": [
            {"name": "mois", "expression": "`mois`"},
            {"name": "ca_cumule", "expression": "`ca_cumule`"}], "disaggregated": True}}],
        "spec": {"version": 3, "widgetType": "line", "encodings": {
            "x": {"fieldName": "mois", "displayName": "Mois", "scale": {"type": "temporal"}},
            "y": {"fieldName": "ca_cumule", "displayName": "CA cumulé (TND)", "scale": {"type": "quantitative"}, "format": TND}},
            "frame": {"title": "CA cumulé (toutes ventes)", "showTitle": True,
                      "description": "Équivalent de la mesure DAX « CA Cumulé ».", "showDescription": True}}},
     "position": pos(0, 17, 12, 5)},
    table("top-clients", "Top 5 clients", "ds_top_clients", [
        ("rang", "Rang"), ("client", "Client"), ("pays", "Pays"), ("ville", "Ville"), ("segment", "Segment"),
        ("ca", "CA (TND)", MONEY_TABLE), ("nb_achats", "Achats")], pos(0, 22, 7, 5),
        desc="Classement RANK() sur le CA, équivalent de la mesure DAX « Top 5 Clients »."),
    table("ca-annuel", "CA par année et croissance", "ds_annuel", [
        ("annee", "Année"), ("ca", "CA (TND)", MONEY_TABLE),
        ("ca_annee_precedente", "CA année précédente"), ("croissance", "Croissance")],
        pos(7, 22, 5, 5)),
]

# ------------------------------------------------------------------ page 2 : retours
p2 = [
    text("titre-retours", ["# Analyse des retours\n"], pos(0, 0, 12, 1)),
    text("sous-titre-retours", [
        "Quels produits sont les plus retournés ? Quel segment de clients retourne le plus ?\n"], pos(0, 1, 12, 1)),
    counter("kpi-nb-retours", "Nombre de retours", "ds_ventes", measure_field("Nb Retours"),
            {"type": "number-plain", "decimalPlaces": {"type": "max", "places": 0}}, pos(0, 2, 4, 3)),
    counter("kpi-montant-retourne", "Montant retourné", "ds_ventes", measure_field("Montant Retourne"), TND,
            pos(4, 2, 4, 3), "{{ @formatted }} TND"),
    counter("kpi-taux-retour", "Taux de retour", "ds_ventes", measure_field("Taux Retour"), PCT, pos(8, 2, 4, 3)),
    bar_measure("retour-segment", "Taux de retour par segment", "segment", "Segment", "Taux Retour", "Taux de retour",
                PCT, pos(0, 5, 6, 6)),
    bar_measure("retour-categorie", "Nombre de retours par catégorie", "categorie", "Catégorie", "Nb Retours",
                "Retours", {"type": "number-plain"}, pos(6, 5, 6, 6)),
    table("top-produits-retournes", "Top 10 des produits les plus retournés", "ds_retours_produits", [
        ("nom_produit", "Produit"), ("categorie", "Catégorie"), ("nb_retours", "Retours"),
        ("qte_retournee", "Quantité retournée"), ("nb_lignes", "Lignes de vente"), ("taux_retour", "Taux de retour", PCT)],
        pos(0, 11, 12, 9)),
]

# ------------------------------------------------------------------ filtres globaux
def filt(name, field, label, x):
    q = f"f_{field}"
    return {"widget": {
        "name": name,
        "queries": [{"name": q, "query": {"datasetName": "ds_ventes",
                                         "fields": [{"name": field, "expression": f"`{field}`"}], "disaggregated": False}}],
        "spec": {"version": 2, "widgetType": "filter-multi-select",
                 "encodings": {"fields": [{"fieldName": field, "queryName": q, "displayName": label}]},
                 "frame": {"title": label, "showTitle": True}}},
        "position": pos(x, 0, 3, 2)}

filters = [filt("filtre-annee", "annee", "Année", 0), filt("filtre-pays", "pays", "Pays", 3),
           filt("filtre-categorie", "categorie", "Catégorie", 6), filt("filtre-segment", "segment", "Segment", 9)]

dashboard = {
    "datasets": datasets,
    "pages": [
        {"name": "ventes", "displayName": "Ventes", "pageType": "PAGE_TYPE_CANVAS", "layoutVersion": "GRID_V1", "layout": p1},
        {"name": "retours", "displayName": "Analyse des retours", "pageType": "PAGE_TYPE_CANVAS", "layoutVersion": "GRID_V1", "layout": p2},
        {"name": "filtres", "displayName": "Filtres", "pageType": "PAGE_TYPE_GLOBAL_FILTERS", "layoutVersion": "GRID_V1", "layout": filters},
    ],
    "uiSettings": {"theme": {
        "canvasBackgroundColor": {"light": "#F7F9FB", "dark": "#1F272D"},
        "widgetBackgroundColor": {"light": "#FFFFFF", "dark": "#11171C"},
        "widgetBorderColor": {"light": "#FFFFFF", "dark": "#11171C"},
        "fontColor": {"light": "#11171C", "dark": "#E8ECF0"},
        "selectionColor": {"light": "#2272B4", "dark": "#8ACAFF"},
        "visualizationColors": ["#0072B2", "#E69F00", "#009E73", "#CC79A7", "#D55E00", "#56B4E9", "#F0E442"],
        "widgetHeaderAlignment": "LEFT"}},
}

json.dump(dashboard, open(OUT, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print("ok", OUT)
