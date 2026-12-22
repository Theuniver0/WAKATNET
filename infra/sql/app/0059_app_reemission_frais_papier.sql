-- WAKATNET — migration 0059 : réémission des tickets importés, remplaçant déjà vendu et frais papier doublés.
-- Revue du 21/12/2026, mineur (docs/REVUE_COMPLETE_2026-12-21.md) ; migration 0050 (réémission), 0020 (frais papier).
--
-- Défaut 1 : app.reemission_reconcilier() jugeait le remplaçant « inutilisé » sur activated_at seul, alors que
-- app._import_inutilise compte aussi les Accept de auth_log. Un remplaçant déjà vendu et accepté, dont le Start est
-- encore dans le spool, était expiré : le client était refusé (« expiré ») à sa reconnexion.
-- Correctif 1 : même critère que _import_inutilise (activation, activation inscrite, Accept). Un remplaçant qui a servi
-- donne l'alerte « reemission_double », comme si les deux étaient activés.
-- Défaut 2 : dans le cas « reemission_double », app.frais_papier_prelever prélevait un frais pour chacun des deux
-- tickets : le propriétaire payait deux fois pour un seul ticket physique.
-- Correctif 2 : un seul frais par couple (ancien, remplaçant), au premier activé ; l'autre n'est plus candidat.
-- Fonctions reprises de 0050 et 0020, mêmes signatures, mêmes droits (CREATE OR REPLACE les garde).
SET ROLE wakatnet_owner;

-- Vrai si le jumeau de réémission du ticket (son remplaçant, ou le ticket qu'il remplace) a déjà payé son frais papier.
CREATE FUNCTION app._frais_papier_du_jumeau(p_voucher bigint)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = app, ledger, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM app.voucher v JOIN app.voucher j ON j.id = v.reemis_par OR j.reemis_par = v.id
                   JOIN ledger.transaction x ON x.cle = 'frais_papier:voucher:' || j.id
                  WHERE v.id = p_voucher)
$$;
REVOKE ALL ON FUNCTION app._frais_papier_du_jumeau(bigint) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.frais_papier_prelever(p_limite integer DEFAULT 500)
RETURNS integer
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = app, ledger, pg_temp
AS $$
DECLARE
  r   record;
  v_n integer := 0;
  v_f bigint;
BEGIN
  -- Un tour à la fois : deux appels concurrents prélèveraient chacun un des deux jumeaux (relecture d'argent du 22/12).
  PERFORM pg_advisory_xact_lock(hashtext('frais_papier_prelever'));
  FOR r IN
    SELECT v.id, v.tenant_id, v.f_prix_xof, t.offline_fee_bps, t.offline_fee_min
      FROM app.voucher v JOIN app.tenant t ON t.id = v.tenant_id
     WHERE v.activated_at IS NOT NULL
       -- Jamais rétroactif : seuls les tickets activés après la mise en service des frais (I3).
       AND v.activated_at >= t.frais_papier_depuis
       -- Un frais nul n'écrit rien : il ne doit pas rester candidat à chaque tour (I2, famine).
       AND ledger.commission(v.f_prix_xof, t.offline_fee_bps, t.offline_fee_min) > 0
       AND NOT EXISTS (SELECT 1 FROM app.payment p WHERE p.voucher_id = v.id)
       AND NOT EXISTS (SELECT 1 FROM ledger.transaction x WHERE x.cle = 'frais_papier:voucher:' || v.id)
       -- 0059 : un ticket réémis et son remplaçant sont UN ticket physique : un seul frais pour les deux.
       AND NOT app._frais_papier_du_jumeau(v.id)
     ORDER BY v.id
     LIMIT greatest(1, least(p_limite, 5000))
  LOOP
    -- Revérifié dans la boucle : les deux jumeaux peuvent être candidats au même tour.
    CONTINUE WHEN app._frais_papier_du_jumeau(r.id);
    v_f := ledger.commission(r.f_prix_xof, r.offline_fee_bps, r.offline_fee_min);
    IF v_f > 0 THEN
      PERFORM ledger.ecrire('frais_papier:voucher:' || r.id, 'frais_papier', 'voucher:' || r.id,
        r.offline_fee_bps, r.offline_fee_min,
        jsonb_build_array(jsonb_build_object('compte', 'proprietaire:' || r.tenant_id || ':credits', 'debit', v_f),
                          jsonb_build_object('compte', 'plateforme:produit:frais_papier', 'credit', v_f)));
      PERFORM app._alerte_credits(r.tenant_id);
      v_n := v_n + 1;
    END IF;
  END LOOP;
  RETURN v_n;
END;
$$;

CREATE OR REPLACE FUNCTION app.reemission_reconcilier()
RETURNS integer
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = app, pg_temp
AS $$
DECLARE
  n integer := 0;
  r record;
BEGIN
  -- 0059 : le remplaçant a « servi » s'il est activé, s'il a une activation, ou s'il a été ACCEPTÉ (vendu, Start encore
  -- dans le spool : retard du lecteur, mode dégradé de B). Avant, activated_at seul : un tel remplaçant était expiré
  -- et le client refusé (« expiré ») à sa reconnexion.
  FOR r IN SELECT o.id AS ancien, o.tenant_id, nv.id AS nouveau,
                  (nv.activated_at IS NOT NULL
                   OR EXISTS (SELECT 1 FROM radius.activation a WHERE a.voucher_id = nv.id)
                   OR EXISTS (SELECT 1 FROM radius.auth_log l WHERE l.voucher_id = nv.id AND l.resultat = 'Accept'))
                    AS nouveau_a_servi
             FROM app.voucher o JOIN app.voucher nv ON nv.id = o.reemis_par
            WHERE o.reemis_par IS NOT NULL AND o.activated_at IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM app.audit_log a
                               WHERE a.tenant_id = o.tenant_id AND a.objet = 'ticket:' || o.id
                                 AND a.action IN ('reemission_conflit', 'reemission_double'))
            FOR UPDATE OF nv LOOP
    IF NOT r.nouveau_a_servi THEN
      -- Revérifié dans l'UPDATE (instantané neuf) : authorize lit sans verrou, un Accept a pu s'écrire depuis le curseur.
      UPDATE app.voucher SET expires_at = now()
       WHERE id = r.nouveau AND activated_at IS NULL
         AND NOT EXISTS (SELECT 1 FROM radius.activation a WHERE a.voucher_id = r.nouveau)
         AND NOT EXISTS (SELECT 1 FROM radius.auth_log l WHERE l.voucher_id = r.nouveau AND l.resultat = 'Accept');
      IF NOT FOUND THEN CONTINUE; END IF;              -- a servi entre-temps : le tour suivant donne l'alerte « double »
      INSERT INTO app.audit_log (tenant_id, acteur, action, objet, details)
      VALUES (r.tenant_id, 'plateforme', 'reemission_conflit', 'ticket:' || r.ancien,
              jsonb_build_object('remplacant_expire', r.nouveau));
    ELSE
      INSERT INTO app.audit_log (tenant_id, acteur, action, objet, details)
      VALUES (r.tenant_id, 'plateforme', 'reemission_double', 'ticket:' || r.ancien,
              jsonb_build_object('remplacant', r.nouveau));
    END IF;
    n := n + 1;
  END LOOP;
  RETURN n;
END;
$$;

RESET ROLE;
