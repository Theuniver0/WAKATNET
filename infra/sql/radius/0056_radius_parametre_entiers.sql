-- WAKATNET — migration 0056 : paramètres entiers hors « devinette_ » contrôlés eux aussi.
-- Revue du 21/12/2026, mineur (docs/REVUE_COMPLETE_2026-12-21.md) ; ADR 0006 (C2 : seuils en SQL).
--
-- Défaut : le contrôle parametre_seuils_entiers (0009) ne couvre que les clés « devinette_% ». Une valeur non
-- entière posée à la main dans coupure_tentatives_max faisait lever radius.mark_cut à chaque appel (conversion de
-- _param_entier) : toute la coupure s'arrêtait. acct_interim_interval_s est converti (::integer) dans authorize :
-- une valeur fausse y aurait fait échouer l'authentification elle-même.
-- Correctif : même règle que 0009 (entier de 1 à 999 999) pour ces deux clés. Les valeurs en place (5, 120) la
-- respectent ; ALTER TABLE échouerait sinon, sans rien changer.
SET ROLE wakatnet_owner;

ALTER TABLE radius.parametre ADD CONSTRAINT parametre_entiers
  CHECK (cle NOT IN ('coupure_tentatives_max', 'acct_interim_interval_s') OR valeur ~ '^[1-9][0-9]{0,5}$');

RESET ROLE;
