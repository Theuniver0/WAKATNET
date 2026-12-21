# Revue complète du 21/12/2026

- **Base relue** : `main` au commit `d712467`, sans changement de code depuis la revue du 15/11 (`docs/REVUE_COMPLETE_2026-11-15.md`), dont tous les constats restaient ouverts.
- **Méthode** : quatre relecteurs indépendants en lecture seule (API et argent ; SQL et FreeRADIUS ; production ; wg-agent, RouterOS et tableau de bord). Chaque constat marqué ✔ a été relu dans le code.
- **Exécuté** : `go vet` et `go test` de wg-agent ; les 53 migrations et `fumee.sh` sur une base PostgreSQL 16 jetable ; `LISTEN` sur une vraie réplique jetable (refusé).

## Échecs CI relevés

| Job | Run | Cause | État au 21/12 |
|---|---|---|---|
| `radius` (ci, 15/11) | 43657001667 | inventaire de `test_droits.py` sans la fonction de la migration 0053 | corrigé par 1d2deb9 ; inventaire comparé à une base migrée : exact |
| `sauvegarde`, `ansible` (nuit, 12→14/11) | 43325079917 | apt réécrit en https sans autorité de certification dans l'image | corrigé par 0875067 ; le rouge du 14/11 est une relance sur l'ancien commit |
| `charge` (même run) | idem | `grep -c` sort en 1 sans résultat, sous `pipefail` | corrigé par 0875067 |
| `sauvegarde` (nuit, 23/11) | 45158790752 | construction des images ~18 min au lieu d'une, puis blocage dans `docker build` de l'image S3 jusqu'au délai de 45 min | ponctuel (27 nuits vertes ensuite) ; cause probable : pip (`moto[server]` non verrouillé) ou miroir apt lent ; non prouvable, `docker build -q >/dev/null` jette la sortie |

Processus : la PR #40 a été fusionnée avec `radius` rouge (`enforce_admins` désactivé). Le dépôt est public : sans activité pendant 60 jours, GitHub désactive les tâches planifiées (`nuit` vers le 14/01/2027, à vérifier).

## Bloquants nouveaux

- **B1 ✔ sûr** — wg-agent fait `LISTEN` avant son premier tour (`apps/wg-agent/agent.go:201`) ; PostgreSQL le refuse en récupération : sur B, aucun pair n'est jamais posé (mode dégradé impossible, enrôlement à deux nœuds en échec, A figé après une bascule).
- **B2 ✔ sûr** — aucune procédure ne crée `wg0` ni n'installe `/opt/wakatnet/bin/wg-agent` ; FreeRADIUS écoute sur `wg0_ip`.
- **B3 sûr** — `essai-restauration.sh` n'écrit son JSON qu'en fin de réussite : un échec laisse le `"ok": true` précédent (jusqu'à 35 jours sans alerte).

## Importants nouveaux

| # | Constat | Où | Certitude |
|---|---|---|---|
| I1 | Accounting-On rejoué après une session : époque incrémentée, session coupée en deux, consommation comptée deux fois | `0008_radius_sessions.sql:180`, `:415` | ✔ mécanisme reproduit en base |
| I2 | Compte marchand non remplaçable tant qu'un paiement CREATED sans jeton est ouvert (24 h glissantes) | `0037:41-43`, `paiement.ts:114-117` | ✔ sûr |
| I3 | Expiration à 3 min, page EXPIRED sans interrogation et « Nouvel achat » : double paiement | `0037:117`, `portail.ts:312-315` | ✔ mécanisme sûr |
| I4 | `login-by` jamais posé ; l'auto-connexion envoie le code en clair (http-pap) | `routeros.ts:291`, `portail.ts:76-93` | probable (CHR) |
| I5 | Planificateur d'entretien avec `sensitive` | `routeros.ts:316`, `:333` | ✔ conception |
| I6 | `pg_ctl`, `pg_rewind` hors du PATH sous `sudo -u postgres` (Debian) | `rejoindre-en-replique.sh:28`, `:47` | sûr |
| I7 | `WAKATNET_API_URL_PUBLIQUE` non exigée en production | `config.ts:75` | ✔ sûr |
| I8 | Archive Ansible avec les fichiers non suivis (`--others`), `*.env` non ignoré | `noeud_wakatnet/tasks/main.yml:74` | probable |
| I9 | `wakatnet-fantomes` en `User=freerad` avec le mot de passe `wk_maint` | `wakatnet-fantomes.service:11,14` | probable |

## Mineurs nouveaux

API : erreurs brutes journalisées (`enrolement.ts:243/253/278`) ; `POST /v1/lots` 500 sur une quantité géante (`exploitation.ts:225`) ; `openapi.yaml` en retard ; montant de reversement non borné ; webhook en double rappelle `verify()`.
SQL : `app.tenant` sans RLS ; `coupure_tentatives_max` sans `CHECK` ; `migrer.sh` vérifie hors du verrou ; réémission jugée sur `activated_at` seul et frais papier doublés.
Infra : `unarchive` ne retire rien ; règle nft du lien IPv4 seulement ; `PrivateTmp` et verrou pgBackRest ; modèle de `secret.conf` faux ; Node 22.23.4 en CI contre 22.23.0 ; `sauvegarde.sh:76` masque un échec de migration.
wg-agent et tableau de bord : garde anti-effacement muette ; rotation de clé de nœud ; quota consommé à chaque clic ; codes bruts dans `login.html` ; 503 sur `/v1/moi` déconnecte ; `useCharge` sans chargement ; « Suspendre » sans confirmation.
