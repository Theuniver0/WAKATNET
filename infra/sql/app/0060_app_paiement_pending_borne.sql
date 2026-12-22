-- WAKATNET — migration 0060 : un paiement MoneyFusion ne passe plus à PENDING plus de 90 s après sa création.
-- Relecture d'argent de la migration 0054 (règle 4, 21/12/2026) ; ADR 0024 ; 0022 (paiement_transition).
--
-- Défaut : 0054 cesse de compter comme « ouvert » un paiement MoneyFusion sans jeton créé il y a plus de 2 min, en
-- supposant que le jeton est noté dans les secondes qui suivent la création (charge() borné à 15 s). La borne n'était
-- garantie qu'en pratique : une transition CREATED → PENDING qui attendrait plus de 2 min le verrou de la ligne
-- pouvait encore noter le jeton et remettre l'URL au client, après un remplacement du compte marchand.
-- Correctif : la base refuse elle-même ce passage au-delà de 90 s (le paiement reste CREATED et expire comme les
-- autres) ; l'API ne remet l'URL que si la transition a bien rendu PENDING (tout autre statut, EXPIRED compris : pas d'URL).
-- Fonction reprise de 0022, même signature, mêmes droits (CREATE OR REPLACE les garde).
SET ROLE wakatnet_owner;

CREATE OR REPLACE FUNCTION app.paiement_transition(p_reference text, p_vers text, p_reference_fournisseur text,
                                        p_montant bigint, p_devise text, p_origine text)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = app, ledger, pg_temp
AS $$
DECLARE
  v_p       app.payment%ROWTYPE;
  v_t       app.tenant%ROWTYPE;
  v_code    text;
  v_voucher bigint;
  v_comm    bigint;
  v_essai   integer;
BEGIN
  IF p_vers NOT IN ('PENDING', 'SUCCEEDED', 'FAILED', 'EXPIRED') THEN
    RAISE EXCEPTION 'transition vers % interdite par cette fonction', p_vers;
  END IF;
  SELECT * INTO v_p FROM app.payment p WHERE p.reference = p_reference FOR UPDATE;
  IF NOT FOUND THEN RETURN 'inconnu'; END IF;
  IF v_p.statut = p_vers OR v_p.statut IN ('SUCCEEDED', 'REFUNDED', 'MISMATCH') THEN
    RETURN v_p.statut;                               -- idempotence ; états finaux intouchables ici
  END IF;
  -- 0060 : MoneyFusion, page remise trop tard. Au-delà de 90 s après sa création, un paiement sans jeton reste CREATED,
  -- sans jeton ni URL remise au client : 0054 ne le compte plus comme ouvert après 2 min (remplacement du compte
  -- permis), il ne doit donc plus pouvoir être payé. Horloge réelle (clock_timestamp) : now() daterait le début de la
  -- transaction, avant une éventuelle attente du verrou ci-dessus. 30 s de marge sous les 2 min de 0054.
  IF p_vers = 'PENDING' AND v_p.fournisseur = 'moneyfusion' AND v_p.reference_fournisseur IS NULL
     AND v_p.cree_le < clock_timestamp() - interval '90 seconds' THEN
    RETURN v_p.statut;
  END IF;
  IF p_vers = 'PENDING' AND v_p.statut <> 'CREATED' THEN RETURN v_p.statut; END IF;
  IF p_vers = 'FAILED' AND v_p.statut NOT IN ('CREATED', 'PENDING') THEN RETURN v_p.statut; END IF;
  IF p_vers = 'EXPIRED' AND v_p.statut NOT IN ('CREATED', 'PENDING') THEN RETURN v_p.statut; END IF;

  IF p_vers = 'SUCCEEDED' AND (p_montant IS DISTINCT FROM v_p.montant OR p_devise IS DISTINCT FROM v_p.devise) THEN
    UPDATE app.payment SET statut = 'MISMATCH', maj_le = now(),
           reference_fournisseur = coalesce(left(p_reference_fournisseur, 128), reference_fournisseur),
           detail = detail || jsonb_build_object('mismatch', jsonb_build_object('montant', p_montant, 'devise', p_devise))
     WHERE id = v_p.id;
    INSERT INTO app.audit_log (tenant_id, acteur, action, objet, details)
    VALUES (v_p.tenant_id, 'plateforme', 'alerte_paiement_mismatch', 'paiement:' || v_p.id,
            jsonb_build_object('attendu', v_p.montant, 'recu', p_montant, 'devise', p_devise, 'origine', p_origine));
    RETURN 'MISMATCH';
  END IF;

  IF p_vers = 'SUCCEEDED' THEN
    SELECT * INTO STRICT v_t FROM app.tenant t WHERE t.id = v_p.tenant_id;
    -- Ticket depuis le forfait FIGÉ à l'achat (0022) ; même générateur que app.voucher_creer.
    -- Un paiement sans copie (créé avant 0022) prend le forfait courant, comme avant.
    IF v_p.detail ? 'forfait' THEN
      v_code := NULL;
      FOR v_essai IN 1 .. 5 LOOP
        BEGIN
          v_code := app.generer_code(8);
          INSERT INTO app.voucher (tenant_id, plan_id, code, f_prix_xof, f_uptime_limit_s, f_validity_s, f_data_limit_bytes,
                                   f_rate_limit, f_devices, f_bind_mac, f_scope, f_site_id)
          VALUES (v_p.tenant_id, v_p.plan_id, v_code, (v_p.detail #>> '{forfait,prix_xof}')::bigint,
                  (v_p.detail #>> '{forfait,uptime_limit_s}')::integer, (v_p.detail #>> '{forfait,validity_s}')::integer,
                  (v_p.detail #>> '{forfait,data_limit_bytes}')::bigint, v_p.detail #>> '{forfait,rate_limit}',
                  (v_p.detail #>> '{forfait,devices}')::integer, (v_p.detail #>> '{forfait,bind_mac}')::boolean,
                  v_p.detail #>> '{forfait,scope}', (v_p.detail #>> '{forfait,site_id}')::bigint);
          EXIT;
        EXCEPTION WHEN unique_violation THEN
          v_code := NULL;                                -- collision de code (rare) : nouveau tirage
        END;
      END LOOP;
      IF v_code IS NULL THEN RAISE EXCEPTION 'impossible de générer un code unique'; END IF;
    ELSE
      v_code := app.voucher_creer(v_p.tenant_id, v_p.plan_id);
    END IF;
    SELECT v.id INTO STRICT v_voucher FROM app.voucher v WHERE v.tenant_id = v_p.tenant_id AND v.code = v_code;
    UPDATE app.payment SET statut = 'SUCCEEDED', voucher_id = v_voucher, maj_le = now(),
           reference_fournisseur = coalesce(left(p_reference_fournisseur, 128), reference_fournisseur),
           detail = CASE WHEN v_p.statut = 'EXPIRED'
                         THEN detail || jsonb_build_object('succes_apres_expiration', now()) ELSE detail END
     WHERE id = v_p.id;
    v_comm := ledger.commission(v_p.montant, v_t.commission_bps, v_t.commission_min);
    IF v_comm > 0 THEN
      PERFORM ledger.ecrire('commission:paiement:' || v_p.id, 'commission', 'paiement:' || v_p.id,
        v_t.commission_bps, v_t.commission_min,
        jsonb_build_array(jsonb_build_object('compte', 'proprietaire:' || v_p.tenant_id || ':credits', 'debit', v_comm),
                          jsonb_build_object('compte', 'plateforme:produit:commission', 'credit', v_comm)));
    END IF;
    INSERT INTO app.audit_log (tenant_id, acteur, action, objet, details)
    VALUES (v_p.tenant_id, 'plateforme', CASE WHEN v_p.statut = 'EXPIRED' THEN 'paiement_succes_apres_expiration'
                                              ELSE 'paiement_confirme' END,
            'paiement:' || v_p.id, jsonb_build_object('origine', p_origine, 'voucher_id', v_voucher, 'commission', v_comm));
    PERFORM app._alerte_credits(v_p.tenant_id);
    RETURN 'SUCCEEDED';
  END IF;

  UPDATE app.payment SET statut = p_vers, maj_le = now(),
         reference_fournisseur = coalesce(left(p_reference_fournisseur, 128), reference_fournisseur)
   WHERE id = v_p.id;
  RETURN p_vers;
END;
$$;

RESET ROLE;
