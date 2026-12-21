-- WAKATNET — migration 0054 : remplacement du compte marchand bloqué par des paiements que rien ne peut vérifier.
-- Revue du 21/12/2026, I2 (docs/REVUE_COMPLETE_2026-12-21.md ; ADR 0024 ; garde de la migration 0037).
--
-- Défaut : tout remplacement du compte marchand répondait 409 tant qu'un paiement CREATED, PENDING, EXPIRED ou FAILED
-- restait dans sa fenêtre de vérification (24 h). Or chaque achat dont charge() échoue (lien API régénéré ou révoqué
-- chez MoneyFusion) reste CREATED SANS jeton, et MoneyFusion ne se consulte QUE par ce jeton (moneyfusion.ts, verify) :
-- ces paiements ne seront jamais vérifiés, quel que soit le compte. Le propriétaire ne pouvait donc pas saisir son
-- nouveau lien tant que des clients réessayaient (fenêtre glissante), et un tiers pouvait entretenir le blocage.
--
-- Règle : un paiement MoneyFusion sans jeton, créé depuis plus de 2 minutes, ne compte plus comme « ouvert ».
--   - 2 minutes : charge() est borné à 15 s au plus (DELAI_CHARGE_MS) ; au-delà, un paiement sans jeton n'a reçu
--     aucune page de paiement (le jeton est noté AVANT que le client ne reçoive la page, paiement.ts) : le client
--     n'a donc rien pu payer sur l'ancien compte ;
--   - un paiement plus récent reste compté : son charge() peut être en vol, et le jeton noté ensuite devrait être
--     vérifié avec l'ancien compte (raison de la garde de 0037) ;
--   - les autres fournisseurs (mock) gardent la règle de 0037 : leur verify() peut lire un paiement par notre seule
--     référence.
-- Hypothèse à confirmer avec MoneyFusion (ADR 0024, risques) : aucun débit possible sans passage par la page hébergée.
--
-- Les migrations précédentes sont immuables : fonctions reprises de 0037, mêmes signatures, SECURITY DEFINER et search_path.
SET ROLE wakatnet_owner;

CREATE FUNCTION app._paiements_ouverts(p_tenant bigint)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = app, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM app.payment p
                  WHERE p.tenant_id = p_tenant
                    AND p.statut IN ('CREATED', 'PENDING', 'EXPIRED', 'FAILED') AND p.verifier_jusqu_au > now()
                    AND NOT (p.fournisseur = 'moneyfusion' AND p.reference_fournisseur IS NULL
                             AND p.cree_le < now() - interval '2 minutes'))
$$;
REVOKE ALL ON FUNCTION app._paiements_ouverts(bigint) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.compte_marchand_enregistrer(p_fournisseur text, p_cles bytea)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = app, pg_temp
AS $$
DECLARE
  v_tenant bigint := app.tenant_courant();
  v_webhook text;
BEGIN
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'compte marchand sans propriétaire (contexte RLS absent)'; END IF;
  -- 0037 : verrou de la ligne AVANT le contrôle. Un paiement_creer en cours (FOR SHARE) est attendu ; le contrôle
  -- ci-dessous, instruction suivante, le voit alors validé. Un paiement_creer qui arrive après attend notre fin.
  PERFORM 1 FROM app.compte_marchand m WHERE m.tenant_id = v_tenant FOR UPDATE;
  IF EXISTS (SELECT 1 FROM app.compte_marchand m WHERE m.tenant_id = v_tenant) AND app._paiements_ouverts(v_tenant) THEN
    RAISE EXCEPTION 'changement de compte marchand impossible : paiements encore ouverts' USING ERRCODE = 'object_in_use';
  END IF;
  INSERT INTO app.compte_marchand (tenant_id, fournisseur, cles) VALUES (v_tenant, p_fournisseur, p_cles)
  ON CONFLICT (tenant_id) DO UPDATE SET fournisseur = EXCLUDED.fournisseur, cles = EXCLUDED.cles, maj_le = now()
  RETURNING webhook_id INTO v_webhook;
  INSERT INTO app.audit_log (tenant_id, acteur, action, objet, details)
  VALUES (v_tenant, 'tenant:' || v_tenant, 'compte_marchand_enregistre', 'compte_marchand', jsonb_build_object('fournisseur', p_fournisseur));
  RETURN v_webhook;
END;
$$;
REVOKE ALL ON FUNCTION app.compte_marchand_enregistrer(text, bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.compte_marchand_enregistrer(text, bytea) TO wk_api;

CREATE OR REPLACE FUNCTION app.compte_marchand_avant_verification(p_verification boolean)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = app, pg_temp
AS $$
DECLARE
  v_tenant bigint := app.tenant_courant();
BEGIN
  IF v_tenant IS NULL THEN RAISE EXCEPTION 'compte marchand sans propriétaire (contexte RLS absent)'; END IF;
  IF EXISTS (SELECT 1 FROM app.compte_marchand m WHERE m.tenant_id = v_tenant) AND app._paiements_ouverts(v_tenant) THEN
    RETURN 'paiements_ouverts';
  END IF;
  IF NOT coalesce(p_verification, true) THEN RETURN 'ok'; END IF;
  -- Le verrou sérialise le compte : des requêtes parallèles ne dépassent pas la limite.
  PERFORM pg_advisory_xact_lock(hashtext('compte_marchand:verification:' || v_tenant));
  IF (SELECT count(*) FROM app.compte_marchand_verification v
       WHERE v.tenant_id = v_tenant AND v.le > now() - interval '1 hour') >= 5 THEN
    RETURN 'trop_de_verifications';
  END IF;
  INSERT INTO app.compte_marchand_verification (tenant_id) VALUES (v_tenant);
  DELETE FROM app.compte_marchand_verification v WHERE v.tenant_id = v_tenant AND v.le < now() - interval '1 hour';
  RETURN 'ok';
END;
$$;
REVOKE ALL ON FUNCTION app.compte_marchand_avant_verification(boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.compte_marchand_avant_verification(boolean) TO wk_api;

RESET ROLE;
