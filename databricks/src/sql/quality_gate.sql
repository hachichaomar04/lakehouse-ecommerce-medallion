-- =====================================================================================
-- Contrôle qualité entre Silver et Gold (Partie 6, Q25 / Q26)
-- Tâche SQL du job : si le taux de quarantaine dépasse le seuil, raise_error() fait
-- échouer la tâche, et la tâche Gold (qui en dépend) n'est pas exécutée.
-- Paramètres : :catalog, :seuil (job parameters).
-- =====================================================================================
SELECT
  lignes_bronze,
  lignes_quarantaine,
  taux_quarantaine_pct,
  CAST(:seuil AS DECIMAL(5, 2)) AS seuil_pct,
  detail_rejets,
  CASE
    WHEN taux_quarantaine_pct > CAST(:seuil AS DECIMAL(5, 2)) THEN
      raise_error(concat('QUALITY GATE ECHEC : taux de quarantaine ', taux_quarantaine_pct,
                         ' % > seuil ', :seuil, ' % (', lignes_quarantaine, ' / ', lignes_bronze,
                         ' lignes). Publication Gold bloquee.'))
    ELSE 'OK : seuil respecte, publication vers Gold autorisee'
  END AS controle
FROM IDENTIFIER(:catalog || '.silver.qualite');
