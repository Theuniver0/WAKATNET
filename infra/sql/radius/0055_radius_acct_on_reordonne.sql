-- WAKATNET — migration 0055 : Accounting-On rejoué après les événements d'une session plus récente.
-- Revue du 21/12/2026, I1 (docs/REVUE_COMPLETE_2026-12-21.md ; ADR 0006 §1, §8 ; ADR 0015 §2).
--
-- Défaut : radius.acct_on_off incrémentait l'époque du routeur sans égard aux sessions déjà ouvertes à l'époque
-- courante et démarrées après la réception du On. Avec deux spools (nœuds A et B), l'ordre de rejeu entre spools
-- n'est pas garanti : Start(T+2) et Interim rejoués, puis On(T+1). La session (correctement laissée ouverte) restait
-- à l'ancienne époque ; l'Interim suivant, cherché à la nouvelle, créait une seconde ligne avec l'Acct-Session-Time
-- cumulé. authorize et l'épuisement additionnent duree_s : le client perdait le temps déjà consommé une seconde
-- fois (Session-Timeout 1080 au lieu de 2280 dans la reproduction), et l'ancienne ligne restait ouverte.
-- Correctif : ces sessions passent à la nouvelle époque, avec leur clé d'idempotence (aucun conflit possible : la
-- nouvelle époque n'a encore aucune clé). Fonction reprise de 0008, même signature, mêmes droits.
-- Chemin critique : accounting seulement (wk_acct, lecteur du spool) ; authorize n'est pas modifiée.
SET ROLE wakatnet_owner;

CREATE OR REPLACE FUNCTION radius.acct_on_off(p_src text, p_received_epoch text)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = radius, pg_temp
AS $$
DECLARE
  v_routeur app.router%ROWTYPE;
  v_recu    timestamptz;
BEGIN
  IF p_src IS NOT NULL AND pg_input_is_valid(p_src, 'inet') THEN
    -- FOR NO KEY UPDATE : sérialise les On d'un routeur sans bloquer les clés étrangères
    -- (auth_log, session) qui prennent FOR KEY SHARE sur ce routeur (revue du ticket 06).
    SELECT * INTO v_routeur FROM app.router r WHERE r.overlay_ip = p_src::inet FOR NO KEY UPDATE;
  END IF;
  IF v_routeur.id IS NULL OR p_received_epoch IS NULL OR p_received_epoch !~ '^[0-9]{1,11}$' THEN
    INSERT INTO radius.acct_quarantaine (fonction, motif, donnees)
    VALUES ('acct_on_off', CASE WHEN v_routeur.id IS NULL THEN 'routeur_inconnu' ELSE 'donnee_invalide' END,
            jsonb_build_object('p_src', p_src, 'p_received_epoch', p_received_epoch));
    RETURN 'quarantaine';
  END IF;
  v_recu := to_timestamp(p_received_epoch::bigint);
  UPDATE radius.lecteur_battement SET dernier_recu = greatest(dernier_recu, least(v_recu, now())), traite_le = now();
  IF v_routeur.dernier_acct_on_le IS NOT NULL AND v_recu <= v_routeur.dernier_acct_on_le THEN
    RETURN 'ok';
  END IF;
  UPDATE radius.session s SET arrete_le = greatest(s.dernier_evenement_le, s.started_at), cause_fin = 'Accounting-On'
   WHERE s.router_id = v_routeur.id AND s.router_epoch = v_routeur.epoch
     AND s.arrete_le IS NULL AND s.started_at <= v_recu;
  -- 0055 : une session de l'époque courante démarrée APRÈS la réception de ce On (On rejoué après elle : deux
  -- spools A et B, ou retard du lecteur) appartient à l'époque qui commence. Elle y passe avec sa clé
  -- d'idempotence ; sinon l'Interim suivant, cherché à la nouvelle époque, ouvrait une seconde session et la
  -- consommation du ticket était comptée deux fois (revue du 21/12/2026, I1).
  UPDATE radius.acct_cle k SET router_epoch = v_routeur.epoch + 1
    FROM radius.session s
   WHERE k.router_id = v_routeur.id AND k.router_epoch = v_routeur.epoch
     AND s.id = k.session_id AND s.started_at = k.session_started_at
     AND s.arrete_le IS NULL AND s.started_at > v_recu;
  UPDATE radius.session s SET router_epoch = v_routeur.epoch + 1
   WHERE s.router_id = v_routeur.id AND s.router_epoch = v_routeur.epoch
     AND s.arrete_le IS NULL AND s.started_at > v_recu;
  UPDATE app.router r SET epoch = r.epoch + 1, dernier_acct_on_le = v_recu WHERE r.id = v_routeur.id;
  RETURN 'ok';
END;
$$;
REVOKE ALL ON FUNCTION radius.acct_on_off(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION radius.acct_on_off(text, text) TO wk_acct;

RESET ROLE;
