#!/usr/bin/env bash
# WAKATNET — matrice T du cœur RADIUS, en une commande (ADR 0008 §3).
#
#   radius/tests/run.sh            # passage PROBANT : pile neuve, tous les tests, preuves, secrets
#   radius/tests/run.sh -k t02     # sous-ensemble (arguments transmis à pytest) ; la preuve
#                                  # T10 dans le journal n'est alors pas exigée
#   GARDER_PILE=1 radius/tests/run.sh   # garde la pile pour un diagnostic LOCAL (jamais publié)
#
# Code de sortie non nul au premier échec. Exige Docker et Docker Compose
# (sous Windows : depuis WSL2).
set -euo pipefail

ICI="$(cd "$(dirname "$0")" && pwd)"
cd "$ICI"
# --profile ha : le nœud B (T13) n'est démarré qu'à son étape, mais « down » doit l'emporter aussi.
C="docker compose -f compose.yml --profile ha"

# Toute la sortie de ce script (pytest compris) est aussi écrite dans un fichier,
# analysé par la recherche de secrets à la fin (ADR 0008 §6).
SORTIE_RUN="$(mktemp)"
exec > >(tee -a "$SORTIE_RUN") 2>&1

etape() { printf '\n=== %s ===\n' "$*"; }
echec() { echo "ÉCHEC : $*" >&2; exit 1; }

nettoyer() {
  if [ "${GARDER_PILE:-0}" != 1 ]; then
    $C down -v --remove-orphans >/dev/null 2>&1 || true
    rm -f jeu.secrets jeu-radius.secrets
  fi
  rm -f "$SORTIE_RUN"
}
trap nettoyer EXIT

etape "Pile neuve"
$C down -v --remove-orphans >/dev/null 2>&1 || true

etape "Secrets jetables (non versionnés)"
umask 077
alea() { head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
{
  echo "POSTGRES_PASSWORD=$(alea)"
  echo "WAKATNET_PG_RADIUS_PASSWORD=$(alea)"
  echo "WAKATNET_PG_ACCT_PASSWORD=$(alea)"
  echo "WAKATNET_PG_MAINT_PASSWORD=$(alea)"
  echo "WAKATNET_PG_COA_PASSWORD=$(alea)"
  echo "WAKATNET_PG_TEST_PASSWORD=$(alea)"
  echo "WAKATNET_PG_REPLICATION_PASSWORD=$(alea)"
  echo "WAKATNET_PG_REWIND_PASSWORD=$(alea)"
  echo "WAKATNET_PG_SANTE_PASSWORD=$(alea)"
  echo "WAKATNET_PG_RAPPROCHEMENT_PASSWORD=$(alea)"
  echo "WAKATNET_SECRET_R1=$(alea)"
  echo "WAKATNET_SECRET_R2=$(alea)"
  echo "WAKATNET_SECRET_R3=$(alea)"
} > jeu.secrets
grep -E '^WAKATNET_PG_(RADIUS|ACCT)_PASSWORD=' jeu.secrets > jeu-radius.secrets
umask 022

etape "Construction du conteneur de test"
# --build-arg sans valeur : Docker lit le proxy dans l'environnement, sans l'écrire
# sur la ligne de commande ni dans l'historique de l'image.
docker build -q --network host -f Dockerfile.testeur -t wakatnet-testeur:local \
  --build-arg http_proxy --build-arg https_proxy . >/dev/null

etape "Démarrage de PostgreSQL et migrations de production"
$C up -d postgres testeur
PRET=0
for _ in $(seq 1 60); do
  if $C exec -T postgres pg_isready -h 127.0.0.1 -U wakatnet_admin -d wakatnet >/dev/null 2>&1; then PRET=1; break; fi
  sleep 1
done
[ "$PRET" = 1 ] || echec "PostgreSQL n'est pas prêt après 60 s"
# Deux exécutions simultanées (revue du 21/12/2026) : le verrou les sérialise, la seconde voit chaque fichier déjà
# appliqué sous le verrou ; toutes deux doivent réussir.
MIGR2="$(mktemp)"
$C exec -T postgres bash /depot/infra/sql/migrer.sh > "$MIGR2" 2>&1 & PID_MIGR2=$!
$C exec -T postgres bash /depot/infra/sql/migrer.sh
wait "$PID_MIGR2" || { tail -20 "$MIGR2"; rm -f "$MIGR2"; echec "migrer.sh lancé en même temps qu'un autre a échoué"; }
rm -f "$MIGR2"
echo "deux migrer.sh simultanés : réussis tous les deux"

etape "Garde-fou ADR 0007 : les migrations seules ne créent aucun objet de test"
OBJETS_TEST="$($C exec -T postgres psql -X -tA -U wakatnet_admin -d wakatnet -c "
  SELECT string_agg(x, ', ') FROM (
    SELECT 'rôle ' || rolname AS x FROM pg_roles
     WHERE rolname NOT LIKE 'pg\_%' AND rolname NOT IN ('wakatnet_admin', 'wakatnet_owner', 'wk_radius', 'wk_acct', 'wk_maint', 'wk_coa', 'wk_api', 'wk_wg', 'wk_replication', 'wk_rewind', 'wk_sante', 'wk_rapprochement')
    UNION ALL
    SELECT 'fonction ' || p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname IN ('app', 'radius') AND p.proname ILIKE '%test%'
    UNION ALL
    SELECT 'extension ' || extname FROM pg_extension WHERE extname NOT IN ('plpgsql', 'pgcrypto')
  ) t")"
[ -z "$OBJETS_TEST" ] || echec "objets inattendus après les seules migrations : $OBJETS_TEST"
echo "aucun rôle, aucune fonction ni extension de test"

etape "Démarrage de FreeRADIUS (configuration de production)"
$C up -d freeradius

etape "Garde de version FreeRADIUS (>= 3.2.10, jamais 3.2.9)"
VERSION="$($C exec -T freeradius freeradius -v 2>/dev/null | sed -n 's/.*FreeRADIUS Version \([0-9.]*\).*/\1/p' | head -1)"
echo "FreeRADIUS $VERSION"
python3 - "$VERSION" <<'PY'
import sys
v = tuple(int(x) for x in sys.argv[1].split("."))
if v == (3, 2, 9) or v < (3, 2, 10):
    sys.exit(f"version refusée : {sys.argv[1]} (exigé : >= 3.2.10, jamais 3.2.9 — E-FR-1)")
PY

etape "radiusd -C sur la configuration de production"
$C exec -T freeradius freeradius -C >/dev/null || echec "configuration invalide"
echo "configuration valide"
# FreeRADIUS accepte un lifetime vide (= 0 : cache sans fin, désactivation en base
# sans effet ; constaté le 11/11/2026). La garde verifier-env.sh doit donc le refuser.
$C exec -T freeradius sh /opt/wakatnet/verifier-env.sh >/dev/null || echec "garde : environnement de test refusé"
for v in WAKATNET_CLIENT_LIFETIME WAKATNET_PG_RADIUS_PASSWORD WAKATNET_PG_ACCT_PASSWORD; do
  if $C exec -T freeradius env -u "$v" sh /opt/wakatnet/verifier-env.sh >/dev/null 2>&1; then
    echec "la garde accepte un environnement sans $v"
  fi
done
if $C exec -T freeradius env WAKATNET_CLIENT_LIFETIME=0 sh /opt/wakatnet/verifier-env.sh >/dev/null 2>&1; then
  echec "la garde accepte WAKATNET_CLIENT_LIFETIME=0"
fi
echo "garde verifier-env.sh : refuse une variable absente ou un lifetime nul (attendu)"

PRET=0
for _ in $(seq 1 30); do
  # Journal lu d'abord : sous pipefail, « logs | grep -q » est faux quand grep s'arrête tôt
  # (SIGPIPE sur docker logs). Constaté le 12/11/2026 sur la garde du journal PostgreSQL.
  if grep -q "Ready to process requests" <<<"$($C logs freeradius 2>&1)"; then PRET=1; break; fi
  sleep 1
done
[ "$PRET" = 1 ] || echec "FreeRADIUS n'est pas prêt après 30 s"

etape "Tests (pytest)"
set +e
$C exec -T testeur pytest -p no:cacheprovider -q "$@"
CODE=$?
set -e

T10=0
if [ "$#" = 0 ]; then
  etape "Preuve T10 dans le journal du serveur"
  # Écrite seulement en debug niveau 1 (-x), et stdout est mis en tampon : on attend
  # jusqu'à 15 s. Exigée pour le premier paquet (r4) ET pour un client en cache (r1) :
  # sinon un rejet pour une autre cause (rate_limit…) passerait pour une preuve.
  T10=1
  for _ in $(seq 1 15); do
    J="$($C logs --no-color freeradius 2>&1 | grep "does not contain required Message-Authenticator" || true)"
    if grep -q "host 10.213.1.40:" <<<"$J" && grep -q "host 10.213.1.10:" <<<"$J"; then T10=0; break; fi
    sleep 1
  done
  if [ "$T10" = 0 ]; then
    echo "lignes trouvées pour 10.213.1.40 (premier paquet) et 10.213.1.10 (en cache)"
  else
    echo "ABSENTES : rejet T10 non tracé pour les deux routeurs"
  fi
fi

INDISPO=0
if [ "$#" = 0 ]; then
  etape "Base indisponible : accounting découplé (ticket 04)"
  # Le conteneur de test ne pilote pas Docker : run.sh arrête, fige et relance la base
  # entre deux étapes de test_t04_indispo.py (ADR 0008, amendement du ticket 04).
  # Chaque étape doit compter exactement « 1 passed » : une étape ignorée est un échec.
  pas() {
    local sortie
    sortie="$($C exec -T -e WAKATNET_ETAPE="$1" -e WAKATNET_SANS_FIXTURES=1 testeur \
              pytest -p no:cacheprovider -q -s "${2:-test_t04_indispo.py}" 2>&1)" || true
    printf '%s\n' "$sortie" | grep -vE '^\s*$' | tail -4
    if ! grep -q "1 passed" <<<"$sortie" || grep -qE "[0-9]+ (failed|errors?)" <<<"$sortie"; then
      printf '%s\n' "$sortie" | grep -E '^E |Error|assert' | head -20
      echo "étape $1 : ÉCHEC"
      INDISPO=1
    fi
  }
  pret_pg() {
    for _ in $(seq 1 60); do
      $C exec -T postgres pg_isready -h 127.0.0.1 -U wakatnet_admin -d wakatnet >/dev/null 2>&1 && return 0
      sleep 1
    done
    echo "PostgreSQL ne redémarre pas"; INDISPO=1
  }
  pas a
  echo "--- base ARRÊTÉE"
  $C stop postgres >/dev/null 2>&1
  pas b
  sleep 10   # ATTENTE_S de test_t04_indispo.py : l'activation doit valoir la réception, pas le rejeu
  $C start postgres >/dev/null 2>&1 && pret_pg
  pas c
  echo "--- base FIGÉE (docker compose pause)"
  $C pause postgres >/dev/null 2>&1
  pas d
  sleep 10
  $C unpause postgres >/dev/null 2>&1 && pret_pg
  pas e
  [ "$INDISPO" = 0 ] && echo "accounting : réponse immédiate base arrêtée et figée ; rejeu complet, sans perte ni doublon"

  etape "Base indisponible : silence, compteurs, démarrage sans base, retour (ticket 08)"
  # ADR 0009. Même mécanique que ci-dessus ; l'orchestration est décrite dans test_t08_indispo.py.
  INDISPO_AVANT="$INDISPO"
  T8=test_t08_indispo.py
  pas f "$T8"
  echo "--- base ARRÊTÉE"
  $C stop postgres >/dev/null 2>&1
  pas g "$T8"
  echo "--- radiusd REDÉMARRÉ, base toujours arrêtée"
  DEPUIS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  $C restart freeradius >/dev/null 2>&1
  PRET=0
  for _ in $(seq 1 30); do
    if grep -q "Ready to process requests" <<<"$($C logs --since "$DEPUIS" freeradius 2>&1)"; then PRET=1; break; fi
    sleep 1
  done
  if [ "$PRET" = 1 ]; then echo "radiusd prêt sans base"; else echo "radiusd ne démarre pas sans base"; INDISPO=1; fi
  pas h "$T8"
  echo "--- base relancée pendant l'étape i (3 s après son début)"
  # Attente par PID : un « wait » nu attendrait aussi le tee de la redirection du début,
  # qui ne se termine qu'à la sortie du script (blocage constaté le 11/11/2026).
  ( sleep 3; $C start postgres >/dev/null 2>&1 ) &
  RELANCE=$!
  pas i "$T8"
  wait "$RELANCE" || { echo "relance de la base en échec"; INDISPO=1; }
  pret_pg
  pas j "$T8"
  echo "--- base FIGÉE"
  $C pause postgres >/dev/null 2>&1
  pas k "$T8"
  echo "--- base reprise pendant l'étape l (3 s après son début)"
  ( sleep 3; $C unpause postgres >/dev/null 2>&1 ) &
  RELANCE=$!
  pas l "$T8"
  wait "$RELANCE" || { echo "reprise de la base en échec"; INDISPO=1; }
  pret_pg
  [ "$INDISPO" = "$INDISPO_AVANT" ] && echo "base indisponible : silence compté, accounting immédiat, démarrage sans base, retour < retry_delay + 1 s"

  etape "T13 : PostgreSQL de A arrêté, le nœud B authentifie sur sa réplique (phase 5, ticket 02)"
  # ADR 0015 §1 et §2. Slot et ligne de pg_hba.conf : posés ici comme le fera le déploiement.
  INDISPO_AVANT="$INDISPO"
  $C exec -T postgres psql -X -q -v ON_ERROR_STOP=1 -U wakatnet_admin -d wakatnet \
    -c "SELECT pg_create_physical_replication_slot('noeud_b')" >/dev/null
  # Les deux sens : pg_hba.conf est copié dans B par pg_basebackup, et servira au retour de A (ticket 03).
  # Sous-réseau entier en test : le conteneur ponctuel du retour de A n'a pas d'adresse garantie.
  $C exec -T postgres bash -c 'printf "%s\n" "host replication wk_replication 172.29.215.0/24 scram-sha-256" >> "$PGDATA/pg_hba.conf"'
  $C exec -T postgres psql -X -q -U wakatnet_admin -d wakatnet -c "SELECT pg_reload_conf()" >/dev/null
  $C up -d postgres_b >/dev/null 2>&1
  PRET=0
  for _ in $(seq 1 90); do
    $C exec -T postgres_b pg_isready -q -h 127.0.0.1 -U wakatnet_admin -d wakatnet 2>/dev/null && { PRET=1; break; }
    sleep 1
  done
  if [ "$PRET" = 1 ]; then echo "réplique B prête"; else echo "la réplique B ne démarre pas"; $C logs --tail 30 postgres_b; INDISPO=1; fi
  DEPUIS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  $C up -d freeradius_b >/dev/null 2>&1
  PRET=0
  for _ in $(seq 1 30); do
    if grep -q "Ready to process requests" <<<"$($C logs --since "$DEPUIS" freeradius_b 2>&1)"; then PRET=1; break; fi
    sleep 1
  done
  if [ "$PRET" = 1 ]; then echo "FreeRADIUS B prêt"; else echo "FreeRADIUS B ne démarre pas"; INDISPO=1; fi
  T13=test_t13.py
  pas t13a "$T13"
  echo "--- PostgreSQL de A ARRÊTÉ"
  $C stop postgres >/dev/null 2>&1
  pas t13b "$T13"
  sleep 10   # ATTENTE_S de test_t13.py : l'activation doit valoir la réception par B, pas le rejeu
  $C start postgres >/dev/null 2>&1 && pret_pg
  pas t13c "$T13"
  [ "$INDISPO" = "$INDISPO_AVANT" ] && echo "T13 : B authentifie sur sa réplique ; son spool se vide dans A au retour, à l'instant de réception"

  etape "Promotion manuelle de B et retour de A en réplique (phase 5, ticket 03)"
  INDISPO_AVANT="$INDISPO"
  PROMOUVOIR=(env WAKATNET_PG_PAIR=172.29.215.5 PGUSER=wakatnet_admin WAKATNET_JOURNAL_NOEUD=/tmp/noeud.log
              WAKATNET_FUMEE=/depot/infra/sql/fumee.sh bash /depot/infra/noeud/promouvoir-b.sh --raison "essai de la matrice")
  pas p1 test_promotion.py
  # Garde 2 : A répond, la promotion est refusée (code 1), B reste une réplique.
  if printf 'PROMOUVOIR\n' | $C exec -T postgres_b "${PROMOUVOIR[@]}" >/dev/null 2>&1; then
    echo "ÉCHEC : promouvoir-b.sh accepte alors que A répond"; INDISPO=1
  else
    echo "promotion refusée tant que A répond (attendu)"
  fi
  # Garde 3 : confirmation absente ou fausse : abandon.
  if printf 'oui\n' | $C exec -T postgres_b env WAKATNET_PG_PAIR=172.29.215.99 PGUSER=wakatnet_admin \
       WAKATNET_JOURNAL_NOEUD=/tmp/noeud.log bash /depot/infra/noeud/promouvoir-b.sh --raison "essai" >/dev/null 2>&1; then
    echo "ÉCHEC : promotion sans la confirmation PROMOUVOIR"; INDISPO=1
  else
    echo "promotion abandonnée sans la confirmation exacte (attendu)"
  fi
  # Revue du 15/11 (P1) : journal non inscriptible (cas de production : /var/log/wakatnet sans droit pour postgres) :
  # refus AVANT toute question ni action, avec un message clair. Le banc ne passe plus seulement par /tmp.
  sortie_p1="$(printf 'PROMOUVOIR\n' | $C exec -T postgres_b env WAKATNET_PG_PAIR=172.29.215.99 PGUSER=wakatnet_admin \
       WAKATNET_JOURNAL_NOEUD=/proc/wakatnet-interdit/noeud.log bash /depot/infra/noeud/promouvoir-b.sh --raison "essai" 2>&1)" \
    && { echo "ÉCHEC : promotion lancée sans journal inscriptible"; INDISPO=1; }
  if printf '%s' "$sortie_p1" | grep -q "non inscriptible" && ! printf '%s' "$sortie_p1" | grep -q "Tapez PROMOUVOIR"; then
    echo "promotion refusée d'emblée sans journal inscriptible (attendu)"
  else
    echo "ÉCHEC : journal non inscriptible mal signalé : $sortie_p1"; INDISPO=1
  fi
  echo "--- PostgreSQL de A ARRÊTÉ (perte de A simulée)"
  T0="$(date +%s.%N)"
  $C stop postgres >/dev/null 2>&1
  pas p1b test_promotion.py
  if printf 'PROMOUVOIR\n' | $C exec -T postgres_b "${PROMOUVOIR[@]}"; then
    T1="$(date +%s.%N)"
    echo "chronométré : arrêt de A → B primaire et fumée passée en $(awk -v a="$T0" -v b="$T1" 'BEGIN { printf "%.1f", b - a }') s"
  else
    echo "ÉCHEC : promotion de B"; INDISPO=1
  fi
  pas p2 test_promotion.py
  echo "--- retour de A en réplique de B (pg_rewind, conteneur ponctuel, A arrêté)"
  T2="$(date +%s.%N)"
  # Mots de passe : fichier 0600 hors des données, écrit depuis l'environnement jetable du test.
  if $C run --rm --no-deps -T --entrypoint bash postgres -c '
        set -euo pipefail
        install -d -o postgres -g postgres -m 0700 /var/lib/postgresql/wakatnet
        umask 077
        printf "%s\n" "172.29.215.6:5432:*:wk_rewind:$WAKATNET_PG_REWIND_PASSWORD" \
                      "172.29.215.6:5432:*:wk_replication:$WAKATNET_PG_REPLICATION_PASSWORD" > /var/lib/postgresql/wakatnet/pgpass
        chown postgres:postgres /var/lib/postgresql/wakatnet/pgpass
        exec gosu postgres env PGDATA=/var/lib/postgresql/data PGPASSFILE=/var/lib/postgresql/wakatnet/pgpass \
             WAKATNET_PG_PAIR=172.29.215.6 WAKATNET_JOURNAL_NOEUD=/tmp/noeud.log bash /depot/infra/noeud/rejoindre-en-replique.sh'; then
    T3="$(date +%s.%N)"
    echo "chronométré : retour de A en réplique (pg_rewind) en $(awk -v a="$T2" -v b="$T3" 'BEGIN { printf "%.1f", b - a }') s"
  else
    echo "ÉCHEC : retour de A en réplique"; INDISPO=1
  fi
  $C start postgres >/dev/null 2>&1 && pret_pg
  pas p3 test_promotion.py
  [ "$INDISPO" = "$INDISPO_AVANT" ] && echo "promotion gardée, B écrit, A revenu en réplique de B, spools vidés dans le nouveau primaire"
fi

etape "Journal du serveur sans ligne d'authentification (ticket 07)"
# auth = no dans radiusd.conf : aucune ligne « Login OK / incorrect », qui porterait le code.
if grep -qE "Login (OK|incorrect)" <<<"$($C logs --no-color freeradius freeradius_b 2>&1)"; then
  echo "ÉCHEC : lignes Login OK / incorrect dans le journal du serveur"
  INDISPO=1
else
  echo "aucune ligne Login OK / incorrect"
fi

etape "Journal de PostgreSQL sans code de ticket (ADR 0006 §10, ticket 08)"
# Les requêtes de FreeRADIUS portent le code en clair : aucune ne doit être recopiée dans
# le journal de la base, même en erreur (délai, droit retiré). Les tests, eux, passent
# leurs paramètres à part (psycopg) : une ligne « radius.f('… » vient donc de FreeRADIUS.
# FUMEEFUM : code fictif (hors alphabet) de fumee.sh, dont les tests provoquent l'échec.
JOURNAL_PG="$($C logs --no-color postgres postgres_b 2>&1 | grep -vF "FUMEEFUM" || true)"
if grep -qE "radius\.(authorize|post_auth|acct_[a-z_]+)\('[^']" <<<"$JOURNAL_PG"; then
  echo "ÉCHEC : requête de FreeRADIUS (avec le code) recopiée dans le journal de PostgreSQL"
  INDISPO=1
else
  echo "aucune requête de FreeRADIUS dans le journal de PostgreSQL"
fi

etape "Recherche de secrets dans les sorties (ADR 0008 §6)"
TROUVE=0
SORTIES="$(mktemp)"
{
  cat "$SORTIE_RUN"
  for s in postgres freeradius testeur postgres_b freeradius_b; do
    $C logs --no-color "$s" 2>&1 || true
    $C exec -T "$s" sh -c 'cat /proc/[0-9]*/cmdline 2>/dev/null | tr "\0" " "' 2>/dev/null || true
  done
} > "$SORTIES"
while IFS='=' read -r cle valeur; do
  [ -z "$cle" ] && continue
  if grep -qF -- "$valeur" "$SORTIES"; then
    echo "SECRET TROUVÉ dans les sorties : $cle"
    TROUVE=1
  fi
done < jeu.secrets
rm -f "$SORTIES"
[ "$TROUVE" = 0 ] && echo "aucun secret dans les sorties (script, pytest, journaux, lignes de commande)"

if [ "$CODE" != 0 ] || [ "$TROUVE" != 0 ] || [ "$T10" != 0 ] || [ "$INDISPO" != 0 ]; then
  etape "ÉCHEC (pytest=$CODE, secrets=$TROUVE, t10_journal=$T10, base_indisponible=$INDISPO)"
  $C logs --no-color --tail 60 freeradius || true
  exit 1
fi
etape "SUCCÈS"
