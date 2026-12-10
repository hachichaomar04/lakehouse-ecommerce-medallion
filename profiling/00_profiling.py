"""
00_profiling.py - Data profiling des sources du TP2 (Lakehouse BI e-commerce)

Objectif : mesurer la qualité des données AVANT d'écrire les règles Silver.
Chaque règle de nettoyage de 02_silver.sql doit être justifiée par un constat de ce rapport.

Usage (depuis la racine du projet) :
    python profiling/00_profiling.py

Entrées : data/raw/*.csv et data/stream/Ventes_stream_2024.json
Sortie  : affichage console + profiling/profiling_report.txt (UTF-8)
Dépendance : pandas
"""
import json
import sys
from collections import Counter
from pathlib import Path

import pandas as pd

ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "data" / "raw"
STREAM_FILE = ROOT / "data" / "stream" / "Ventes_stream_2024.json"
REPORT = Path(__file__).resolve().parent / "profiling_report.txt"

# --- Règles de standardisation retenues (décisions issues du profiling) ---------
MAP_PAYS = {"TN": "Tunisia", "Tunisie": "Tunisia", "Tunisia": "Tunisia",
            "US": "USA", "USA": "USA", "United States": "USA", "États-Unis": "USA",
            "Maroc": "Morocco", "Morocco": "Morocco",
            "UK": "United Kingdom", "France": "France"}
MAP_VILLE = {"TUNISS": "TUNIS", "NY": "NEW YORK", "NEW-YORK": "NEW YORK", "CASA": "CASABLANCA"}
MAP_DEVISE = {"€": "EUR", "$": "USD", "DT": "TND"}
DEVISE_PAR_PAYS = {"Tunisia": "TND", "France": "EUR"}   # sinon USD (décision Q3)


# --- Sortie console + fichier ------------------------------------------------------
class Tee:
    def __init__(self, path):
        self.f = open(path, "w", encoding="utf-8")
        self.out = sys.stdout

    def write(self, s):
        self.f.write(s)
        try:
            self.out.write(s)
        except UnicodeEncodeError:
            self.out.write(s.encode("ascii", "replace").decode())

    def flush(self):
        self.f.flush()
        self.out.flush()


sys.stdout = Tee(REPORT)
pd.set_option("display.width", 200, "display.max_rows", 200, "display.max_columns", 20)


def title(t):
    print(f"\n{'=' * 90}\n{t}\n{'=' * 90}")


def sub(t):
    print(f"\n--- {t}")


def read_csv(name):
    # Tout en texte, comme en Bronze : on ne perd rien et on ne laisse pas pandas deviner.
    return pd.read_csv(DATA_DIR / name, dtype=str, keep_default_na=False)


def num(s):
    return pd.to_numeric(s, errors="coerce")


def to_date(s, fmt="%Y-%m-%d"):
    return pd.to_datetime(s, format=fmt, errors="coerce")


def column_profile(df):
    """Axe 'contenu' : complétude, cardinalité, espaces parasites, exemples."""
    rows = []
    for c in df.columns:
        s = df[c]
        rows.append({
            "colonne": c,
            "vides": int((s.str.strip() == "").sum()),
            "%vides": round(100 * (s.str.strip() == "").mean(), 1),
            "distincts": s.nunique(),
            "espaces_bord": int((s != s.str.strip()).sum()),
            "exemples": ", ".join(s[s != ""].drop_duplicates().head(4)),
        })
    print(pd.DataFrame(rows).to_string(index=False))


def freq(label, s, n=20):
    print(f"{label}: {Counter(s).most_common(n)}")


# --- Chargement --------------------------------------------------------------------
clients = read_csv("Clients.csv")
produits = read_csv("Produits.csv")
ventes = read_csv("Ventes.csv")
taux = read_csv("Taux_change.csv")
with open(STREAM_FILE, encoding="utf-8") as f:
    stream = pd.DataFrame([json.loads(l) for l in f if l.strip()]).astype(str)

# ==================================================================================
title("1. CLIENTS.csv")
print(f"{len(clients)} lignes, {clients.shape[1]} colonnes")
column_profile(clients)

sub("Lignes sans client_id")
print(clients[clients.client_id.str.strip() == ""].to_string())

sub("Unicité de client_id")
cid = clients[clients.client_id.str.strip() != ""]
dups = cid[cid.client_id.duplicated(keep=False)].sort_values("client_id")
print(f"client_id en double : {dups.client_id.nunique()} ids, {len(dups)} lignes, "
      f"dont {cid.duplicated(keep=False).sum()} lignes 100% identiques")

sub("Doublons NON identiques (candidats SCD2) - brut puis standardisé")
std = cid.assign(
    ville=cid.ville.str.strip().str.upper().replace(MAP_VILLE),
    pays=cid.pays.str.strip().map(MAP_PAYS).fillna(cid.pays),
    segment=cid.segment.str.strip().str.upper(),
)
for k, g in dups.groupby("client_id"):
    if len(g.drop_duplicates()) > 1:
        print(g.to_string(), "\n  standardisé :")
        print(std.loc[g.index].drop_duplicates().to_string())
        attrs = [c for c in ("ville", "pays") if std.loc[g.index, c].nunique() > 1]
        print(f"  => changement réel d'attribut suivi (ville/pays) : {attrs or 'AUCUN'}\n")

sub("Domaines de valeurs")
freq("pays", clients.pays)
freq("ville", clients.ville)
freq("segment (repr pour voir les espaces)", clients.segment.map(repr))
freq("date_inscription", clients.date_inscription)

sub("Cohérence ville -> pays (après UPPER/TRIM)")
print(clients[clients.ville != ""].groupby(clients.ville.str.strip().str.upper())["pays"].unique().to_string())

sub("Email")
print(f"vides={(clients.email == '').sum()}  dupliqués={clients[clients.email != ''].email.duplicated().sum()}")

# ==================================================================================
title("2. PRODUITS.csv")
print(f"{len(produits)} lignes")
column_profile(produits)
ids = num(produits.produit_id)
print(f"produit_id : min={ids.min():.0f} max={ids.max():.0f} doublons={produits.produit_id.duplicated().sum()}")
freq("categorie", produits.categorie)
freq("devise", produits.devise)
prix, stock = num(produits.prix), num(produits.stock)
print(f"prix  : non numériques={prix.isna().sum()}  <=0={(prix <= 0).sum()}  min={prix.min()} max={prix.max()}")
print(f"stock : non numériques={stock.isna().sum()}  <0={(stock < 0).sum()}  =0={(stock == 0).sum()}  min={stock.min()} max={stock.max()}")

# ==================================================================================
title("3. TAUX_CHANGE.csv")
column_profile(taux)
td, tr = to_date(taux.date), num(taux.taux_vers_TND)
print(f"période : {td.min().date()} -> {td.max().date()}   dates invalides={td.isna().sum()}   "
      f"doublons (date,devise)={taux.duplicated(['date', 'devise']).sum()}")
full = pd.date_range(td.min(), td.max())
for dv in sorted(taux.devise.unique()):
    m = taux.devise == dv
    missing = len(set(full) - set(td[m]))
    print(f"  {dv}: {m.sum()} lignes, jours manquants={missing}, taux min={tr[m].min()} max={tr[m].max()}")

# ==================================================================================
known_c = set(cid.client_id)
known_p = set(produits.produit_id)


def profile_sales(name, v, date_fmt):
    title(name)
    print(f"{len(v)} lignes, colonnes={list(v.columns)}")
    column_profile(v)

    empty = v.drop(columns=["vente_id"]).apply(lambda r: "".join(r).strip() == "", axis=1)
    sub("Complétude / unicité")
    print(f"lignes vides (seul vente_id rempli) : {empty.sum()}")
    print(f"vente_id en double : {v.vente_id.duplicated().sum()}  dont lignes 100% identiques : {v.duplicated().sum()}")

    full_rows = v[~empty]
    q, m = num(full_rows.quantite), num(full_rows.montant)
    d = to_date(full_rows.date, date_fmt)

    sub("Règles métier")
    print(f"quantite : valeurs={sorted(int(x) for x in q.dropna().unique())}  <0 (retours)={(q < 0).sum()}")
    print(f"montant  : min={m.min()} max={m.max()}  =-10 : {(m == -10).sum()}")
    print(f"montant<=0 & quantite>0 : {((m <= 0) & (q > 0)).sum()}")
    print(f"retour (q<0) & montant<0 : {((q < 0) & (m < 0)).sum()}")
    freq("devise", full_rows.devise)
    print(f"dates invalides : {d.isna().sum()} {Counter(full_rows.date[d.isna()]).most_common(3)}  "
          f"période : {d.min()} -> {d.max()}")
    print(f"dates hors couverture Taux_change : {((d < td.min()) | (d > td.max())).sum()}")

    sub("Intégrité référentielle")
    oc = ~full_rows.client_id.isin(known_c)
    op = ~full_rows.produit_id.isin(known_p)
    print(f"client_id inconnus  : {oc.sum()} lignes -> ids {sorted(set(full_rows.client_id[oc]), key=int)}")
    print(f"produit_id inconnus : {op.sum()} lignes -> ids {sorted(set(full_rows.produit_id[op]), key=int)}")
    return v, empty


ventes, ventes_empty = profile_sales("4. VENTES.csv", ventes, "%Y-%m-%d")
stream, _ = profile_sales("5. VENTES_STREAM.json", stream, "%Y-%m-%d %H:%M:%S")
print(f"chevauchement de vente_id avec Ventes.csv : {stream.vente_id.isin(ventes.vente_id).sum()}")

# ==================================================================================
title("6. SIMULATION DE LA QUARANTAINE (décisions Q1, Q2, Q8, Q9, Q10)")
# Q2 : dédoublonnage en gardant la ligne la plus complète
v = ventes.assign(_nb_rempli=(ventes != "").sum(axis=1))
v = v.sort_values("_nb_rempli", ascending=False).drop_duplicates("vente_id").sort_index()
q, m, d = num(v.quantite), num(v.montant), to_date(v.date)
is_empty = v.drop(columns=["vente_id", "_nb_rempli"]).apply(lambda r: "".join(r).strip() == "", axis=1)
rules = {
    "LIGNE_VIDE": is_empty,
    "MONTANT_INVALIDE": ~is_empty & (m <= 0) & (q > 0),
    "DATE_INVALIDE": ~is_empty & d.isna(),
    "CLIENT_INCONNU": ~is_empty & ~v.client_id.isin(known_c),
    "PRODUIT_INCONNU": ~is_empty & ~v.produit_id.isin(known_p),
}
r = pd.DataFrame(rules)
reasons = r.apply(lambda row: " | ".join(k for k, ok in row.items() if ok), axis=1)  # Q10 : raisons concaténées
quarantine = reasons[reasons != ""]
for k, s in rules.items():
    print(f"  {k:17} {s.sum():5}")
print(f"ventes avec plusieurs raisons : {(r.sum(axis=1) > 1).sum()}")
print(f"\nlignes brutes (Bronze)         : {len(ventes)}")
print(f"après dédoublonnage            : {len(v)}")
print(f"lignes en quarantaine          : {len(quarantine)}")
print(f"TAUX DE QUARANTAINE (Q9 : / brut) : {100 * len(quarantine) / len(ventes):.2f} %  (seuil énoncé : 5 %)")
print(f"lignes valides vers Silver     : {len(v) - len(quarantine)}")

# ==================================================================================
title("7. ÉTUDE : le segment dépend-il du comportement d'achat ? (Q6)")
c = cid.drop_duplicates("client_id", keep="last").copy()
c["seg"] = c.segment.str.strip().str.upper().replace("", "(VIDE)")
c["pays_n"] = c.pays.map(MAP_PAYS).fillna(c.pays)
ok = v[(reasons == "")].copy()
ok = ok.merge(c[["client_id", "pays_n"]], on="client_id")
ok["dev"] = ok.devise.str.strip().str.upper().replace(MAP_DEVISE)
ok.loc[ok.dev == "", "dev"] = ok.pays_n.map(DEVISE_PAR_PAYS).fillna("USD")       # Q3
tx = taux.assign(date=to_date(taux.date), taux_vers_TND=num(taux.taux_vers_TND))
ok = ok.assign(date=to_date(ok.date)).merge(tx, left_on=["date", "dev"], right_on=["date", "devise"], how="left")
ok["montant_tnd"] = num(ok.montant).abs() * ok.taux_vers_TND
achats = ok[num(ok.quantite) > 0]
agg = achats.groupby("client_id").agg(nb_ventes=("vente_id", "count"), quantite=("quantite", lambda s: num(s).sum()),
                                      ca_tnd=("montant_tnd", "sum"), nb_produits=("produit_id", "nunique"))
agg = c[["client_id", "seg"]].merge(agg, on="client_id", how="left").fillna(0)
summary = agg.groupby("seg").agg(clients=("client_id", "count"), nb_ventes=("nb_ventes", "mean"),
                                 quantite=("quantite", "mean"), ca_tnd=("ca_tnd", "mean"),
                                 nb_produits=("nb_produits", "mean")).round(1)
print(summary.to_string())
known = summary.drop(index="(VIDE)", errors="ignore")
for col in ("nb_ventes", "quantite", "ca_tnd"):
    spread = 100 * (known[col].max() - known[col].min()) / known[col].mean()
    print(f"écart max entre segments sur {col:9}: {spread:.1f} %")
print("Lecture : si VIP/PREMIUM/STANDARD ont des moyennes quasi égales, le segment n'est pas\n"
      "expliqué par le comportement d'achat -> aucune base statistique pour imputer un segment.")

# ==================================================================================
title("8. IMPUTATION DU SEGMENT PAR LE COMPORTEMENT D'ACHAT (décision Q6 = b)")
# Étape 1 : on écarte les clients sans segment et on mesure CA et poids de chaque segment.
known_c = agg[agg.seg != "(VIDE)"].copy()
unknown_c = agg[agg.seg == "(VIDE)"].copy()
seg_stats = known_c.groupby("seg").agg(clients=("client_id", "count"), ca_total=("ca_tnd", "sum"),
                                       ca_moyen=("ca_tnd", "mean"), ca_median=("ca_tnd", "median"))
seg_stats["%clients"] = (100 * seg_stats.clients / seg_stats.clients.sum()).round(1)
seg_stats["%CA"] = (100 * seg_stats.ca_total / seg_stats.ca_total.sum()).round(1)
print(f"Clients avec segment : {len(known_c)}   sans segment : {len(unknown_c)}")
print(seg_stats.round(1).to_string())

# Étape 2 : seuils de CA qui respectent la répartition observée
# (les X % plus gros clients -> VIP, les Y % suivants -> PREMIUM, le reste -> STANDARD).
# Étape 3 : validation sur les clients dont on connaît le vrai segment.
# On teste plusieurs critères pour voir si l'un d'eux explique le segment.
order = ["VIP", "PREMIUM", "STANDARD"]
shares = seg_stats.loc[order, "clients"] / seg_stats.clients.sum()
cum = shares.cumsum()
hasard = 100 * (shares ** 2).sum()
tout_vip = 100 * shares.max()
print(f"\nRépartition cible : VIP top {100 * shares['VIP']:.1f} %, PREMIUM {100 * shares['PREMIUM']:.1f} % suivants, "
      f"STANDARD {100 * shares['STANDARD']:.1f} % restants")

CRITERES = {
    "ca_tnd": "Chiffre d'affaires (TND)",
    "quantite": "Nombre d'articles achetés (somme des quantités)",
    "nb_ventes": "Nombre d'achats (occurrences dans Ventes)",
    "nb_produits": "Nombre de produits différents",
}
resultats = []
for col, libelle in CRITERES.items():
    sub(f"Critère : {libelle}")
    print("Moyenne par segment :", known_c.groupby("seg")[col].mean().round(1).to_dict())
    s_vip = known_c[col].quantile(1 - cum["VIP"])
    s_prem = known_c[col].quantile(1 - cum["PREMIUM"])

    def regle(x, s_vip=s_vip, s_prem=s_prem):
        return "VIP" if x >= s_vip else "PREMIUM" if x >= s_prem else "STANDARD"

    pred = known_c[col].map(regle)
    acc = 100 * (pred == known_c.seg).mean()
    print(f"Seuils : VIP >= {s_vip:,.1f}   PREMIUM >= {s_prem:,.1f}   sinon STANDARD")
    print("Répartition obtenue (les ex aequo peuvent la décaler) :",
          (100 * pred.value_counts(normalize=True)).round(1).to_dict())
    print("Matrice de confusion (lignes = réel, colonnes = prédit) :")
    print(pd.crosstab(known_c.seg, pred).to_string())
    print(f"Exactitude : {acc:.1f} %")
    resultats.append({"critère": libelle, "exactitude_%": round(acc, 1),
                      "écart_vs_hasard_pts": round(acc - hasard, 1),
                      "imputation_58_clients": dict(Counter(unknown_c[col].map(regle)).most_common())})

sub("Comparaison des critères")
print(pd.DataFrame(resultats).to_string(index=False))
print(f"Références : hasard pondéré = {hasard:.1f} %   |   tout le monde VIP = {tout_vip:.1f} %")
print("Lecture : un critère n'est utile que s'il dépasse nettement le hasard ET la réponse 'tout VIP'.")

print(f"\nRapport écrit dans : {REPORT}")
