// Le contrat OpenAPI (ADR 0012 §4) décrit exactement les routes servies, ni plus ni moins.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { construire } from "../src/app.ts";
import { ouvrirBase } from "../src/base.ts";
import { config } from "./aide.ts";

test("chaque route servie est dans openapi.yaml, et réciproquement", async () => {
  const texte = readFileSync(new URL("../openapi.yaml", import.meta.url), "utf8");
  const contrat = new Set<string>();
  let chemin = "";
  for (const ligne of texte.split("\n")) {
    const p = /^  (\/[^:]+):$/.exec(ligne);
    if (p) { chemin = p[1].replace(/\{([^}]+)\}/g, ":$1"); continue; }
    const m = /^    (get|post|put|patch|delete):/.exec(ligne);
    if (m && chemin) contrat.add(`${m[1].toUpperCase()} ${chemin}`);
  }
  const base = ouvrirBase(config().urlBase);
  const app = construire(config(), base, { journal: false });
  const servies = new Set<string>();
  app.addHook("onRoute", (r) => {
    for (const m of [r.method].flat()) if (m !== "HEAD") servies.add(`${m} ${r.url}`);
  });
  await app.ready();
  await app.close();
  await base.$disconnect();
  assert.deepEqual([...servies].sort(), [...contrat].sort());
});

/** Texte d'une route du contrat (de sa ligne `  /chemin:` à la suivante). */
function section(texte: string, chemin: string): string {
  const debut = texte.indexOf(`\n  ${chemin}:\n`);
  assert.ok(debut >= 0, chemin);
  const suite = texte.slice(debut + 1).search(/\n  \/[^\n]*:\n/);
  return suite < 0 ? texte.slice(debut + 1) : texte.slice(debut + 1, debut + 1 + suite);
}

test("revue du 21/12 (N6) : codes et champs réellement rendus documentés ; plus de description périmée", () => {
  const texte = readFileSync(new URL("../openapi.yaml", import.meta.url), "utf8");
  const codes = (chemin: string) => new Set([...section(texte, chemin).matchAll(/"(\d{3})":/g)].map((m) => m[1]));
  const attendus: [string, string[]][] = [
    ["/v1/verification/confirmer", ["200", "404", "422"]],           // auth.ts : mot de passe exigé (0043)
    ["/v1/totp", ["200", "401", "403", "429"]],                      // auth.ts : secret absent, essais épuisés
    ["/v1/compte-marchand", ["200", "401", "403", "409", "422", "429", "503"]],  // routes-paiement.ts
  ];
  for (const [chemin, l] of attendus) for (const c of l) assert.ok(codes(chemin).has(c), `${chemin} : ${c} non documenté`);
  assert.match(section(texte, "/v1/verification/confirmer"), /required: \[jeton, mot_de_passe\]/);
  const cm = section(texte, "/v1/compte-marchand");
  assert.match(cm, /ips_serveurs:/);
  assert.match(cm, /url_portail:/);
  assert.doesNotMatch(cm, /Propriétaire suspendu"? }|tant que le vrai adaptateur|Changement de fournisseur impossible/);
  assert.doesNotMatch(section(texte, "/webhooks/{fournisseur}/{webhook}"), /; signé,/);
  assert.match(section(texte, "/webhooks/{fournisseur}/{webhook}"), /deja_recu/);
  assert.match(section(texte, "/p/{site}/payer"), /MoneyFusion/);
});
