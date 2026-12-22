#!/usr/bin/env bash
# WAKATNET — essai des tâches noeud_wakatnet/tasks/perimes.yml (revue du 21/12/2026, mineur), sur le poste de contrôle
# seulement (connexion locale, dossiers temporaires, aucun systemd touché). Deux dépôts successifs : le second a perdu
# un script et une minuterie. Attendu : le script et l'unité sont retirés, le reste est gardé ; une liste altérée
# (« .. », chemin absolu) n'efface rien hors de la racine ; un troisième passage ne retire plus rien.
#   WAKATNET_ANSIBLE_BIN=/chemin/vers/venv/bin infra/ansible/essais/perimes.sh
set -euo pipefail
ICI="$(cd "$(dirname "$0")" && pwd)"
BIN="${WAKATNET_ANSIBLE_BIN:-$(dirname "$(command -v ansible-playbook)")}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
echec() { echo "ÉCHEC : $*"; exit 1; }
mkdir -p "$T"/{d1,d2}/infra/{systemd,x} "$T"/{racine,unites,tmp}
echo a > "$T/d1/infra/x/garde.sh"; echo b > "$T/d1/infra/x/retire.sh"
touch "$T/d1/infra/systemd/wakatnet-a.service" "$T/d1/infra/systemd/wakatnet-vieux.timer"
echo a > "$T/d2/infra/x/garde.sh"; touch "$T/d2/infra/systemd/wakatnet-a.service"
echo temoin > "$T/temoin"
cat > "$T/essai.yml" <<YML
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    wakatnet_racine: $T/racine
    noeud_wakatnet_dossier_unites: $T/unites
    noeud_wakatnet_tmp: { path: $T/tmp }
  tasks:
    - name: Archives et livraison, comme main.yml (liste de fichiers seule)
      ansible.builtin.shell: |
        set -e
        cd {{ wakatnet_depot }} && find infra -type f | sort | tar -T - -cf $T/tmp/infra.tar
        tar -cf $T/tmp/code.tar --files-from /dev/null
        tar -xf $T/tmp/infra.tar -C {{ wakatnet_racine }} && cp infra/systemd/* $T/unites/
    - name: Fichiers et unités retirés du dépôt
      ansible.builtin.include_tasks: $ICI/../roles/noeud_wakatnet/tasks/perimes.yml
      vars: { noeud_wakatnet_archives: [infra, code] }
  handlers:
    - name: Recharger systemd
      ansible.builtin.debug: { msg: rechargement }
YML
jouer() { "$BIN/ansible-playbook" -i localhost, "$T/essai.yml" -e "wakatnet_depot=$1" > "$T/jeu.log" 2>&1 || { tail -30 "$T/jeu.log"; echec "ansible-playbook ($1)"; }; }
jouer "$T/d1"
[ -f "$T/racine/infra/x/retire.sh" ] && [ -f "$T/unites/wakatnet-vieux.timer" ] || echec "premier passage incomplet"
# Liste altérée : ces entrées ne doivent rien effacer.
printf '../temoin\n%s/temoin\n' "$T" >> "$T/racine/.livre-infra"
jouer "$T/d2"
[ ! -e "$T/racine/infra/x/retire.sh" ] || echec "script retiré du dépôt resté sur le nœud"
[ ! -e "$T/unites/wakatnet-vieux.timer" ] || echec "unité retirée du dépôt restée installée"
[ -f "$T/racine/infra/x/garde.sh" ] && [ -f "$T/unites/wakatnet-a.service" ] || echec "fichier encore suivi effacé"
[ -f "$T/temoin" ] || echec "une liste altérée a effacé hors de la racine"
jouer "$T/d2"
grep -q "Effacer les fichiers retirés du dépôt" "$T/jeu.log" && grep -A2 "Effacer les fichiers retirés du dépôt" "$T/jeu.log" | grep -q "changed:" \
  && echec "troisième passage : encore un effacement"
echo "périmés : script et unité retirés, fichiers suivis gardés, liste altérée sans effet, troisième passage sans effacement"
echo "SUCCÈS"
