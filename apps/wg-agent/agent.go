// WAKATNET — wg-agent : un tour de réconciliation, et la boucle LISTEN/NOTIFY (ADR 0012 §1).
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"time"

	"github.com/jackc/pgx/v5"
	"golang.zx2c4.com/wireguard/wgctrl/wgtypes"
)

// Interface : la part de wgctrl dont l'agent a besoin (noyau ou wireguard-go, même API).
type Interface interface {
	Device(nom string) (*wgtypes.Device, error)
	ConfigureDevice(nom string, cfg wgtypes.Config) error
}

type Agent struct {
	WG            Interface
	Nom           string
	RetraitMassif bool
	Journal       *slog.Logger
}

func court(k wgtypes.Key) string { return k.String()[:8] + "…" }

// Tour : lit l'état voulu, puis applique. Une erreur de lecture ne change rien à l'interface.
func (a *Agent) Tour(ctx context.Context, lire func(context.Context) ([]Pair, error)) (Plan, error) {
	voulus, err := lire(ctx)
	if err != nil {
		return Plan{}, fmt.Errorf("lecture des pairs : %w (aucun changement)", err)
	}
	dev, err := a.WG.Device(a.Nom)
	if err != nil {
		return Plan{}, fmt.Errorf("interface %s : %w", a.Nom, err)
	}
	p := Planifier(voulus, dev.Peers, a.RetraitMassif)
	if p.Anomalie != "" {
		a.Journal.Error("ANOMALIE", "detail", p.Anomalie)
	}
	if p.Vide() {
		return p, nil
	}
	if err := a.WG.ConfigureDevice(a.Nom, p.Config); err != nil {
		return p, fmt.Errorf("configuration de %s : %w", a.Nom, err)
	}
	for _, x := range p.Ajouts {
		a.Journal.Info("pair ajouté", "cle", court(x.Cle), "ip", x.IP.String())
	}
	for _, x := range p.MisesAJour {
		a.Journal.Info("pair corrigé", "cle", court(x.Cle), "ip", x.IP.String())
	}
	for _, k := range p.Retraits {
		a.Journal.Info("pair retiré", "cle", court(k))
	}
	return p, nil
}

// LireBase : SELECT sur app.wg_pairs() (rôle wk_wg, EXECUTE seul).
func LireBase(conn *pgx.Conn) func(context.Context) ([]Pair, error) {
	return func(ctx context.Context) ([]Pair, error) {
		rows, err := conn.Query(ctx, "SELECT public_key, overlay_ip FROM app.wg_pairs()")
		if err != nil {
			return nil, err
		}
		var lignes [][2]string
		for rows.Next() {
			var l [2]string
			if err := rows.Scan(&l[0], &l[1]); err != nil {
				rows.Close()
				return nil, err
			}
			lignes = append(lignes, l)
		}
		if err := rows.Err(); err != nil {
			return nil, err
		}
		return LirePairs(lignes)
	}
}

// PointVu : IP publique d'un routeur, vue comme point de terminaison de son pair sur wg0 (revue de sécurité M7,
// migration 0032). WireGuard ne la change que sur un paquet authentifié par la clé du routeur.
type PointVu struct {
	Cle string
	IP  netip.Addr
	Vu  time.Time
}

// PointsVus : pairs dont la dernière poignée de main date de moins de 3 min (keepalive de 25 s, nouvelle poignée
// de main toutes les 2 min). Une IPv4 notée en IPv6 est ramenée à l'IPv4. Fonction pure.
func PointsVus(pairs []wgtypes.Peer, maintenant time.Time) []PointVu {
	var out []PointVu
	for _, p := range pairs {
		if p.Endpoint == nil || p.LastHandshakeTime.IsZero() {
			continue
		}
		age := maintenant.Sub(p.LastHandshakeTime)
		if age > 3*time.Minute || age < -time.Minute {
			continue
		}
		ip, ok := netip.AddrFromSlice(p.Endpoint.IP)
		// Une adresse à zone (fe80::…%eth0) ferait échouer tout le lot à la conversion en inet : écartée.
		if !ok || p.Endpoint.Zone != "" {
			continue
		}
		out = append(out, PointVu{Cle: p.PublicKey.String(), IP: ip.Unmap(), Vu: p.LastHandshakeTime})
	}
	return out
}

// Noter : relève les points de terminaison et les écrit. Hors chemin critique : une erreur est seulement
// journalisée par l'appelant, et ne touche jamais aux pairs. Les IP ne sont pas journalisées.
//
// app.wg_points_noter est appelée à CHAQUE fois, même sans point vu : c'est elle qui efface les IP des routeurs
// révoqués ou non revus depuis un jour (T10, docs/CONFORMITE.md). Interface illisible : appel avec des tableaux
// vides, qui ne note rien et purge seulement ; l'erreur de lecture remonte quand même.
func (a *Agent) Noter(ctx context.Context, noter func(context.Context, []PointVu) (int, error)) error {
	dev, errDev := a.WG.Device(a.Nom)
	var points []PointVu
	if errDev == nil {
		points = PointsVus(dev.Peers, time.Now())
	}
	n, err := noter(ctx, points)
	if errDev != nil {
		if err != nil {
			return fmt.Errorf("interface %s : %w ; purge des IP des routeurs : %v", a.Nom, errDev, err)
		}
		return fmt.Errorf("interface %s : %w (IP des routeurs purgées, aucune notée)", a.Nom, errDev)
	}
	if err != nil {
		return fmt.Errorf("IP des routeurs : %w", err)
	}
	if n > 0 {
		a.Journal.Info("IP publiques des routeurs notées", "nombre", n)
	}
	return nil
}

// NoterBase : app.wg_points_noter (rôle wk_wg, EXECUTE seul ; sans effet sur une réplique).
func NoterBase(conn *pgx.Conn) func(context.Context, []PointVu) (int, error) {
	return func(ctx context.Context, points []PointVu) (int, error) {
		// Tableaux vides (jamais NULL) quand aucun point n'est vu : la fonction rend 0 et purge.
		cles := make([]string, len(points))
		ips := make([]string, len(points))
		vus := make([]time.Time, len(points))
		for i, p := range points {
			cles[i], ips[i], vus[i] = p.Cle, p.IP.String(), p.Vu
		}
		var n int
		err := conn.QueryRow(ctx, "SELECT app.wg_points_noter($1::text[], $2::text[]::inet[], $3::timestamptz[])", cles, ips, vus).Scan(&n)
		return n, err
	}
}

// Boucle : connexion (variables PG* de l'environnement), LISTEN, un tour à chaque notification
// et au moins toutes les `periode`. Base perdue : reconnexion après `pause`, aucun retrait.
func (a *Agent) Boucle(ctx context.Context, periode, pause time.Duration) {
	for ctx.Err() == nil {
		if err := a.session(ctx, periode); err != nil && ctx.Err() == nil {
			a.Journal.Error("base", "erreur", err.Error())
			select {
			case <-ctx.Done():
			case <-time.After(pause):
			}
		}
	}
}

// cycle : un tour, puis le relevé des points. Vrai si la session doit s'arrêter (contexte annulé).
// Le relevé suit le tour même quand celui-ci échoue : il relit l'interface lui-même (et purge seulement si elle
// est illisible), si bien que les IP des routeurs ne restent jamais sans purge tant que la base répond.
func (a *Agent) cycle(ctx context.Context, lire func(context.Context) ([]Pair, error), noter func(context.Context, []PointVu) (int, error)) bool {
	if _, err := a.Tour(ctx, lire); err != nil {
		a.Journal.Error("tour", "erreur", err.Error())
		if errors.Is(err, context.Canceled) || ctx.Err() != nil {
			return true
		}
	}
	if err := a.Noter(ctx, noter); err != nil {
		a.Journal.Error("points", "erreur", err.Error())
	}
	return false
}

func (a *Agent) session(ctx context.Context, periode time.Duration) error {
	cfg, err := pgx.ParseConfig("")
	if err != nil {
		return err
	}
	cfg.RuntimeParams["application_name"] = "wakatnet-wg-agent"
	conn, err := pgx.ConnectConfig(ctx, cfg)
	if err != nil {
		return err
	}
	defer conn.Close(context.Background())
	lire := LireBase(conn)
	noter := NoterBase(conn)
	// Revue du 21/12 (B1) : PostgreSQL refuse LISTEN en récupération. Sur une réplique (nœud B, ou A revenu en
	// réplique), l'agent ne faisait donc jamais aucun tour et wg0 restait vide. Réplique : sondage seul, toutes
	// les `periode` ; dès que la base est promue, la session se termine et la suivante pose LISTEN.
	replique, err := enRecuperation(ctx, conn)
	if err != nil {
		return err
	}
	if replique {
		a.Journal.Info("réplique : sondage périodique, sans LISTEN", "periode_s", periode.Seconds())
		for {
			if a.cycle(ctx, lire, noter) {
				return nil
			}
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(periode):
			}
			if replique, err = enRecuperation(ctx, conn); err != nil {
				return err
			}
			if !replique {
				a.Journal.Info("base promue : reconnexion avec LISTEN")
				return nil
			}
		}
	}
	if _, err := conn.Exec(ctx, "LISTEN wakatnet_pairs"); err != nil {
		return err
	}
	for {
		if a.cycle(ctx, lire, noter) {
			return nil
		}
		attente, annuler := context.WithTimeout(ctx, periode)
		_, err := conn.WaitForNotification(attente)
		annuler()
		if err != nil && !errors.Is(err, context.DeadlineExceeded) {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
	}
}

func enRecuperation(ctx context.Context, conn *pgx.Conn) (bool, error) {
	var r bool
	err := conn.QueryRow(ctx, "SELECT pg_is_in_recovery()").Scan(&r)
	return r, err
}
