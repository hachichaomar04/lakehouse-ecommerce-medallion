# Guide Power BI : Partie 5 du TP

Construire le dashboard Power BI sur le schéma `gold` de PostgreSQL : connexion, modèle en étoile,
7 mesures DAX, deux pages de rapport, puis export PDF.

**Livrables :** `powerbi/TP2_Ventes.pbix` et `powerbi/TP2_Ventes.pdf`.

---

## 0. Avant de commencer

Gold doit être à jour. Depuis la racine du projet :

```powershell
.\run_pipeline.bat 20
```

Il faut Power BI Desktop, dans une version récente : le connecteur PostgreSQL y est intégré.

---

## 1. Connexion au schéma gold (5.1)

1. **Accueil → Obtenir des données → Base de données PostgreSQL**.
2. Serveur : `localhost`. Base de données : `vente_dw`. Mode : **Importer**.
3. Identifiants : onglet **Base de données**, utilisateur `postgres` et ton mot de passe.
4. Si Power BI signale que *la connexion n'est pas chiffrée*, clique sur **OK**. C'est normal pour un serveur local.
5. Dans le **Navigateur**, coche **uniquement** ces 5 éléments du schéma `gold` :

   | Cocher | Ne pas cocher |
   |---|---|
   | `gold.fact_ventes` | `gold.fact_ventes_2020` … `gold.fact_ventes_2026` et `gold.fact_ventes_default` : ce sont les partitions, déjà incluses dans `fact_ventes` |
   | `gold.dim_clients` | les schémas `bronze` et `silver` |
   | `gold.dim_clients_current` | |
   | `gold.dim_produits` | |
   | `gold.dim_temps` | |

6. Clique sur **Transformer les données** (et pas sur Charger).

## 2. Power Query : noms et types

1. **Renomme les 5 requêtes** sans le préfixe : `gold fact_ventes` devient `fact_ventes`, et ainsi de suite.
   Les mesures DAX utilisent ces noms courts.
2. Vérifie les types :

   | Table | Colonne | Type |
   |---|---|---|
   | `dim_temps` | `date` | Date |
   | `fact_ventes` | `montant_tnd`, `montant_eur` | Nombre décimal fixe |
   | toutes | les colonnes `*_key` | Nombre entier |

3. **Fermer et appliquer**.

## 3. Modèle en étoile (5.1)

### Relations

Vue **Modèle**. Supprime les relations créées automatiquement si elles sont différentes de celles-ci, puis crée :

| De (plusieurs) | Vers (un) | Cardinalité | Filtrage croisé |
|---|---|---|---|
| `fact_ventes[client_key]` | `dim_clients[client_key]` | Plusieurs à un | Unique |
| `fact_ventes[produit_key]` | `dim_produits[produit_key]` | Plusieurs à un | Unique |
| `fact_ventes[date_key]` | `dim_temps[date_key]` | Plusieurs à un | Unique |

> **Écart volontaire avec l'énoncé (décision Q23).** L'énoncé relie `fact_ventes` à `dim_clients_current`.
> Or `fact_ventes` pointe vers la version du client **valable à la date de la vente** (SCD2).
> Avec `dim_clients_current`, les 14 ventes du client 2 faites à Londres (avant son déménagement à Paris)
> n'auraient plus de client. `dim_clients_current` reste dans le modèle, sans relation, pour lister les
> clients actuels.

### Réglages du modèle

1. **Marquer `dim_temps` comme table de dates** : clic droit sur `dim_temps` → *Marquer comme table de dates* → colonne `date`. C'est obligatoire pour `SAMEPERIODLASTYEAR`.
2. **Ordre de tri** :
   - `dim_temps[nom_mois]` → *Trier par colonne* → `mois` (sinon Août vient avant Janvier) ;
   - `dim_temps[jour_semaine]` → *Trier par colonne* → `num_jour_semaine`.
3. **Hiérarchie Région** : dans `dim_clients`, clic droit sur `pays` → *Créer une hiérarchie*, puis ajoute `ville`.
4. **Masquer les clés techniques** (`*_key`) dans la vue rapport, pour ne garder que des colonnes lisibles.
5. Dans `dim_temps`, passe `annee` en type **Texte**, ou désactive sa synthèse automatique (*Ne pas synthétiser*), pour qu'elle serve de filtre et non de nombre à additionner.

## 4. Mesures DAX (5.2)

1. **Accueil → Entrer des données** → nomme la table `Mesures` → **Charger**.
2. Sélectionne la table `Mesures`, puis **Nouvelle mesure** pour chaque formule.
   Les formules prêtes à coller sont dans [`powerbi/mesures.dax`](../powerbi/mesures.dax).

| Mesure | Formule (résumé) | Format |
|---|---|---|
| CA Total | `SUM(fact_ventes[montant_tnd])` | Décimal, 2 décimales |
| Panier Moyen | `DIVIDE([CA Total], COUNTROWS(fact_ventes))` | Décimal, 2 décimales |
| Taux Retour | `DIVIDE(COUNTROWS(FILTER(... "RETOUR")), COUNTROWS(fact_ventes))` | Pourcentage |
| CA Année Précédente | `CALCULATE([CA Total], SAMEPERIODLASTYEAR(dim_temps[date]))` | Décimal |
| Croissance % | `DIVIDE([CA Total] - [CA Année Précédente], [CA Année Précédente])`, quand une seule année est sélectionnée | Pourcentage |
| Top 5 Clients | `RANKX(ALL(dim_clients[client_id]), [CA Total])` | Nombre entier |
| CA Cumulé | `CALCULATE([CA Total], FILTER(ALL(dim_temps), dim_temps[date] <= MAX(dim_temps[date])))` | Décimal |
| Nb Retours, Quantité Retournée, Montant Retourné | page 2 | Entier / décimal |

**Deux adaptations, expliquées en commentaire dans `mesures.dax` :**
- **Croissance %** ne s'affiche que pour **une année précise**. Sur toute la période, `SAMEPERIODLASTYEAR`
  décale tout le calendrier et donnerait une croissance de 0 %, ce qui est faux.
- **Top 5 Clients** classe par `client_id` et non par ligne de `dim_clients_current` : un client qui a
  déménagé a deux versions, mais il ne compte qu'une fois.

## 5. Page 1 : Ventes (5.3 a-d)

| Zone | Visuel | Champs |
|---|---|---|
| Haut, 4 cartes | **Carte** ×4 | `CA Total`, `Panier Moyen`, `Taux Retour`, `Croissance %` |
| Milieu gauche | **Histogramme groupé** « Ventes par région » | Axe : hiérarchie `Pays > Ville` (le bouton de forage descend du pays à la ville) ; valeur : `CA Total` |
| Milieu droite | **Graphique à barres** « Ventes par catégorie » | Axe : `dim_produits[categorie]` ; valeur : `CA Total` |
| Bas gauche | **Graphique en courbes** « CA mensuel et cumulé » | Axe : `dim_temps[date]` (hiérarchie Année > Mois) ; valeurs : `CA Total` et `CA Cumulé` (axe secondaire) |
| Bas droite | **Tableau** « Top 5 clients » | `dim_clients[client_id]`, `dim_clients[nom]`, `CA Total`, `Top 5 Clients` ; filtre du visuel : `Top 5 Clients` **inférieur ou égal à 5** |
| Gauche ou haut | **Segments** ×4 | `dim_temps[annee]`, `dim_clients[pays]`, `dim_produits[categorie]`, `dim_clients[segment]` |

Pour que la carte **Croissance %** affiche une valeur, sélectionne une année dans le segment Année
(2024 → **-5,80 %**), ou ajoute sur cette carte un filtre de visuel `annee = 2024`.

Pour que les segments filtrent **les deux pages**, sélectionne un segment, puis
**Affichage → Synchroniser les segments** et coche les deux pages.

## 6. Page 2 : Analyse des retours (5.3 e)

| Zone | Visuel | Champs |
|---|---|---|
| Haut, 3 cartes | **Carte** ×3 | `Nb Retours`, `Montant Retourné`, `Taux Retour` |
| Milieu gauche | **Histogramme** « Quel segment retourne le plus ? » | Axe : `dim_clients[segment]` ; valeur : `Taux Retour` ; tri décroissant |
| Milieu droite | **Graphique à barres** « Retours par catégorie » | Axe : `dim_produits[categorie]` ; valeur : `Nb Retours` |
| Bas | **Tableau** « Produits les plus retournés » | `dim_produits[nom_produit]`, `dim_produits[categorie]`, `Nb Retours`, `Quantité Retournée`, `Taux Retour` ; filtre du visuel : **N premiers = 10** selon `Nb Retours` |

## 7. Valeurs de contrôle

Sans aucun filtre, ton rapport doit afficher ces valeurs. Elles sont calculées sur `gold` et identiques
dans la version Databricks.

**Page 1**

| Indicateur | Valeur attendue |
|---|---|
| CA Total | 16 133 227,82 TND |
| Panier Moyen | 2 384,81 TND |
| Taux Retour | 4,97 % |
| Croissance % (année 2024 sélectionnée) | -5,80 % (2023 : 8 307 409,93 ; 2024 : 7 825 817,89) |
| CA Cumulé fin décembre 2024 | 16 133 227,82 TND |

| Pays | CA (TND) | | Catégorie | CA (TND) |
|---|---|---|---|---|
| Tunisia | 7 836 730 | | ELECTRONIQUE | 6 757 958 |
| USA | 3 517 228 | | ALIMENTAIRE | 5 613 893 |
| Morocco | 2 146 726 | | VETEMENTS | 3 761 377 |
| United Kingdom | 1 401 680 | | | |
| France | 1 230 864 | | | |

| Rang | Client | CA (TND) |
|---|---|---|
| 1 | Client_221 | 72 993,40 |
| 2 | Client_183 | 71 267,48 |
| 3 | Client_474 | 70 501,93 |
| 4 | Client_376 | 69 450,63 |
| 5 | Client_125 | 66 011,49 |

**Page 2**

| Indicateur | Valeur attendue |
|---|---|
| Nb Retours | 336 |
| Montant Retourné | 868 895,16 TND |

| Segment | Taux de retour | | Produit le plus retourné | Retours | Quantité |
|---|---|---|---|---|---|
| STANDARD | 5,51 % | | Produit_7 (VETEMENTS) | 9 | 15 |
| PREMIUM | 5,06 % | | Produit_2 (ALIMENTAIRE) | 8 | 13 |
| VIP | 4,83 % | | Produit_81 (VETEMENTS) | 7 | 12 |
| UNKNOWN | 4,17 % | | Produit_65 (VETEMENTS) | 7 | 10 |

**Réponses aux questions de l'énoncé :** les produits les plus retournés sont surtout des **vêtements**
(4 des 5 premiers), et le segment **STANDARD** retourne le plus (5,51 %).

## 8. Enregistrer et exporter (livrables)

1. **Fichier → Enregistrer sous** : `powerbi/TP2_Ventes.pbix`.
2. **Fichier → Exporter → Exporter au format PDF** : `powerbi/TP2_Ventes.pdf`.
3. Publier sur GitHub :

```powershell
git add powerbi
git commit -m "Dashboard Power BI : modele, mesures DAX et export PDF"
git push
```

## Problèmes fréquents

| Symptôme | Cause et solution |
|---|---|
| `Croissance %` vide | Aucune année, ou plusieurs, sont sélectionnées : choisis une seule année |
| `CA Année Précédente` vide ou faux | `dim_temps` n'est pas marquée comme table de dates (section 3) |
| Mois dans le désordre | Trier `nom_mois` par `mois` (section 3) |
| Toutes les lignes du Top 5 ont le rang 1 | La relation `fact_ventes` → `dim_clients` manque, ou la mesure utilise `dim_clients_current` |
| Montants en double | Une partition `fact_ventes_2023`… a été importée en plus de `fact_ventes` : supprime-la |
| Erreur de connexion | PostgreSQL arrêté, ou mauvais mot de passe : teste d'abord avec `psql` |
