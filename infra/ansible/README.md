# Déploiement des nœuds (Ansible)

- **Références** : ADR 0015 §7, `docs/RUNBOOK.md` §5. Ticket : `.scratch/phase-5-haute-disponibilite/issues/06-deploiement.md`.
- **Versions** : ansible-core 2.21.6, modules `ansible.builtin` seulement ; nœud de contrôle sous Linux ou WSL.
- **Usage**, un nœud à la fois, B d'abord :

```bash
ansible-playbook site.yml --limit noeud_b
```

```bash
ansible-playbook site.yml --limit noeud_a
```

## À poser à la main sur chaque nœud, avant le premier passage

Les rôles vérifient la **présence** et les droits de ces fichiers, jamais leur contenu. Aucun ne passe par Ansible ni par le dépôt.

| Fichier | Propriétaire, mode | Contenu |
|---|---|---|
| `/etc/wireguard/wk-noeuds.key` | root, 0600 | clé privée WireGuard du lien entre nœuds (`wg genkey`) |
| `/etc/wireguard/wg0.key` | root, 0600 | clé privée WireGuard de `wg0`, l'interface des routeurs (`wg genkey`) ; sa clé publique (`wg pubkey < /etc/wireguard/wg0.key`) va dans `WAKATNET_NOEUDS` (`cle`) de `api.env` |
| `/etc/wakatnet/freeradius.secrets` | root:freerad, 0640 | `WAKATNET_PG_RADIUS_PASSWORD`, `WAKATNET_PG_ACCT_PASSWORD` |
| `/etc/wakatnet/pg-roles.env` | root, 0600 | les mots de passe des rôles lus par `migrer.sh` (`WAKATNET_PG_*_PASSWORD`) |
| `/etc/wakatnet/api.env`, `coa.env`, `maint.env`, `sante.env`, `wg-agent.env` | root, 0600 | variables des unités (voir chaque unité dans `infra/systemd/`) |
| `/etc/pgbackrest/conf.d/secret.conf` | root:postgres, 0640 (seul fichier admis dans `conf.d`) | `repo1-cipher-pass`, clés S3 ; **copie hors des nœuds obligatoire** |
| `~postgres/.pgpass` (**les deux nœuds**) | postgres, 0600 | lignes `wk_replication` et `wk_rewind` vers l'autre nœud (`wk_rewind` sert aussi à la garde contre le double primaire) |

Variables du frontal et du pare-feu (ADR 0016), dans l'inventaire :
- `frontal_nom_api`, `frontal_nom_portail`, `frontal_courriel_acme` ;
- `frontal_tls`, **par nœud** : `letsencrypt` (le nœud que vise le DNS), `autosigne` (défaut ; la réplique, jusqu'à une bascule : RUNBOOK §3) ou `fourni` ;
- `frontal_ipv6` ;
- `parefeu_port_ssh` : **le port SSH réel**. Une erreur se corrige seule en 5 minutes, par le retour arrière programmé.
- `parefeu_retour_delai` : délai du retour arrière, en secondes (300). Il remet la table et le fichier précédents (audit du 13/11/2026).

Sur le poste de contrôle : **Go**, de la version de `apps/wg-agent/go.mod` ou plus récente. Le rôle `noeud_wakatnet` y compile `wg-agent` (statique, amd64, reproductible) depuis les seuls fichiers suivis par Git, puis le copie dans `/opt/wakatnet/bin/wg-agent` et redémarre l'agent si le binaire a changé (revue du 21/12/2026, B2). Les modules Go sont vérifiés par `go.sum`.

Le rôle `wireguard` crée `wg0` (`wg-quick@wg0`, adresse `wg0_ip`/16, port `parefeu_port_wg0`, aucun pair : `wakatnet-wg-agent` les pose). Un changement de sa configuration redémarre `wg0`, ce qui retire les pairs : l'agent est redémarré aussitôt et les réaligne, mais les routeurs décrochent quelques secondes. FreeRADIUS et l'agent démarrent après `wg0`.

Dans le dépôt de contrôle, non versionnés : `inventaire.yml` (copie de `inventaire.exemple.yml`), `cles/pgdg.asc`, et la clé de l'éditeur de FreeRADIUS. Ces clés publiques sont vérifiées à la main, empreinte comprise.

## Gardes

- Un nœud déclaré **réplique** qui n'en est pas une (ancien primaire, ou installation neuve) n'est jamais effacé. Pour une installation neuve, il faut passer `-e postgresql_reconstruire_replique=true`. Pour un ancien primaire, c'est `infra/noeud/rejoindre-en-replique.sh` (RUNBOOK §4).
- FreeRADIUS : la version est refusée si elle est inférieure à 3.2.10 ou égale à 3.2.9. Sans `freeradius_depot` (dépôt de l'éditeur, **[À CONFIRMER]**), les paquets de la distribution sont refusés.
- nftables : seules les tables de WAKATNET sont rechargées (jamais `flush ruleset`, qui effacerait les règles de Docker).
- Pare-feu public (ADR 0016 §3) : son retrait est programmé dans 5 minutes **avant** son chargement, puis annulé une fois une connexion neuve vérifiée.

## Essai

```bash
WAKATNET_ANSIBLE_BIN=/chemin/du/venv/bin infra/ansible/essais/essai.sh
WAKATNET_ANSIBLE_BIN=/chemin/du/venv/bin WAKATNET_ESSAI_OS=debian13 infra/ansible/essais/essai.sh
```

Le banc lance deux conteneurs avec systemd, et rejoue les gardes, la réplication et l'idempotence.
- **`debian13`** : la cible de production. PostgreSQL 16 et pgBackRest viennent du dépôt PGDG déclaré par le rôle, avec les seuils de production. La clé PGDG est celle du paquet Debian `postgresql-common`, empreinte contrôlée : les clés de `cles/` restent hors du dépôt. Exige `deb.debian.org` et `apt.postgresql.org` à la construction de l'image.
- **`ubuntu2404`** (défaut) : paquets de la distribution, seuil de pgBackRest abaissé au banc.
- **Non couvert par l'essai** : `wireguard` (module du noyau), `noeud_wakatnet` (téléchargement de Node), FreeRADIUS de l'éditeur.
- **VM Debian 13** : reste à jouer avant G-PILOTE pour ces trois rôles (ADR 0004 point 5).
- L'unité systemd de l'API a son propre essai sous Debian 13 : `infra/systemd/essais/unite-api.sh`.
