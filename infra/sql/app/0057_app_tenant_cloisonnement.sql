-- WAKATNET — migration 0057 : app.tenant sous RLS pour wk_api, comme les six tables de 0013.
-- Revue du 21/12/2026, mineur (docs/REVUE_COMPLETE_2026-12-21.md) ; ADR 0012 §6.
--
-- Défaut : wk_api lit (id, suspendu) de app.tenant (0013), mais la table n'était pas dans la boucle RLS. Depuis le
-- contexte d'un propriétaire, l'API pouvait compter tous les propriétaires et savoir lesquels sont suspendus.
-- Correctif : même politique que 0013, sur id. Le code de l'API ne lit pas cette table en direct. Les fonctions qui
-- la lisent sont SECURITY DEFINER (app.session_lire…) ou appelées seulement par elles (app._vente_en_ligne lit des
-- colonnes que wk_api n'a pas) : leur propriétaire n'est pas soumis à la RLS (pas de FORCE ROW LEVEL SECURITY, ADR 0012).
SET ROLE wakatnet_owner;

ALTER TABLE app.tenant ENABLE ROW LEVEL SECURITY;
CREATE POLICY cloisonnement ON app.tenant TO wk_api
  USING (id = app.tenant_courant())
  WITH CHECK (id = app.tenant_courant());

RESET ROLE;
