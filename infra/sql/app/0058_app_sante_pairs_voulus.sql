-- WAKATNET — migration 0058 : app.sante() rend le nombre de pairs voulus sur wg0.
-- Revue du 21/12/2026, mineur (docs/REVUE_COMPLETE_2026-12-21.md) ; ADR 0015 §6 (supervision), ADR 0012 §1 (wg-agent).
--
-- Défaut : au-delà de son seuil (plan.go), wg-agent ne retire AUCUN pair, révocations légitimes comprises, jusqu'à ce
-- qu'on pose WAKATNET_WG_RETRAIT_MASSIF=1. Seule trace : une ligne ERROR toutes les 30 s, qu'aucune règle ne relève.
-- Les tunnels des routeurs révoqués restaient ouverts sans alerte.
-- Correctif : app.sante() rend « pairs_voulus » (les lignes de app.wg_pairs(), celles que l'agent doit poser) ; le
-- collecteur compte les pairs présents sur wg0 et alerte s'il y en a plus (règle « pairs_en_trop » de sante.ts).
-- Fonction reprise de 0034, même signature, mêmes droits (CREATE OR REPLACE les garde).
SET ROLE wakatnet_owner;

CREATE OR REPLACE FUNCTION app.sante()
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = app, radius, pg_temp
AS $$
DECLARE
  v_recuperation boolean := pg_is_in_recovery();
  v_debut timestamptz;
  v_duree numeric;
BEGIN
  -- Sonde : le même chemin que la fumée (ADR 0009 §3), pour un routeur inconnu (refus codé, lecture seule).
  v_debut := clock_timestamp();
  PERFORM radius.authorize('SONDESANTE', '10.213.255.250', '', '');
  v_duree := round(extract(epoch FROM clock_timestamp() - v_debut) * 1000, 2);
  RETURN jsonb_build_object(
    'en_recuperation', CASE WHEN v_recuperation THEN 1 ELSE 0 END,
    'sonde_authorize_ms', v_duree,
    'routeurs_actifs', (SELECT count(*) FROM app.router WHERE actif),
    -- Migration 0033 (M4) : adresses de l'overlay prises, révoquées comprises (jamais réemployées), sur 64 516.
    'overlay_utilise', (SELECT count(*) FROM app.router WHERE overlay_ip << '10.213.0.0/16'::inet),
    -- Migration 0034 (ADR 0019) : e-mails des 24 dernières heures (plafond 200), routeurs enrôlés par des comptes non
    -- validés (plafond 100).
    'courriels_24h', (SELECT count(*) FROM app.courriel_envoye WHERE le > now() - interval '24 hours'),
    'enrolements_non_valides_24h', (SELECT count(*) FROM app.router r JOIN app.tenant n ON n.id = r.tenant_id
                                      WHERE NOT n.valide_admin AND r.enrole_le > now() - interval '24 hours'),
    -- Migration 0032 : routeurs actifs dont wg-agent a noté l'IP publique depuis moins de 10 min.
    'routeurs_ip_recente', (SELECT count(*) FROM app.router WHERE actif AND ip_vue_le > now() - interval '10 minutes'),
    -- Migration 0058 (revue du 21/12/2026) : pairs que wg-agent doit poser sur wg0 ; le collecteur les compare aux pairs
    -- présents. Plus de pairs sur wg0 que voulus : des retraits n'ont pas lieu (garde anti-effacement de l'agent).
    'pairs_voulus', (SELECT count(*) FROM app.wg_pairs()),
    'paiements_pending_15min', (SELECT count(*) FROM app.payment WHERE statut = 'PENDING' AND cree_le < now() - interval '15 minutes'),
    'paiements_mismatch', (SELECT count(*) FROM app.payment WHERE statut = 'MISMATCH'),
    'replicas_en_flux', (SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'),
    'recepteur_en_flux', (SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'),
    -- Retard : sur le primaire, replay_lag des répliques ; sur une réplique, 0 quand tout ce qui est
    -- reçu est rejoué (une nuit sans écriture n'est pas un retard), sinon l'âge du dernier rejeu.
    'replication_retard_s', CASE
      WHEN v_recuperation AND pg_last_wal_receive_lsn() IS NOT DISTINCT FROM pg_last_wal_replay_lsn() THEN 0
      WHEN v_recuperation THEN coalesce(round(extract(epoch FROM now() - pg_last_xact_replay_timestamp())), -1)
      ELSE coalesce((SELECT round(max(extract(epoch FROM replay_lag))) FROM pg_stat_replication), 0) END,
    'alertes_10min', coalesce((SELECT jsonb_object_agg(type, n) FROM (
        SELECT type, count(*) AS n FROM radius.alerte WHERE at > now() - interval '10 minutes' GROUP BY type) x), '{}'::jsonb),
    'auth_5min', coalesce((SELECT jsonb_object_agg(k, n) FROM (
        SELECT resultat || ':' || coalesce(cause, '') AS k, count(*) AS n
          FROM radius.auth_log WHERE at > now() - interval '5 minutes' GROUP BY 1) x), '{}'::jsonb));
END;
$$;

RESET ROLE;
