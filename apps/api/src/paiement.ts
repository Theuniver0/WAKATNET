// WAKATNET — service de paiement : création, webhooks, rapprochement (SPEC §7.2, ADR 0013 §1, §2).
// Tickets : .scratch/phase-3-portail-paiement/issues/03-paiements-mock.md, 04-confirmation-credits.md
//
// A5 : SEUL verify() (appel de serveur à serveur) fait passer un paiement à SUCCEEDED. Le webhook
// n'est qu'un déclencheur ; le navigateur, jamais. Toute transition passe par
// app.paiement_transition (ligne verrouillée, idempotente), qui crée ticket et commission dans la
// même transaction SQL (A7).
import { randomBytes } from "node:crypto";
import {
  FournisseurIndisponible, PaiementRefuse, SignatureInvalide, type RequeteWebhook, masquerNumero, normaliserNumero, versXof,
  type FournisseurPaiement, type LivreurWebhook, type Operateur,
} from "../../../packages/payments/src/index.ts";
import type { Base } from "./base.ts";
import { chiffrer, dechiffrer, hmacNumero } from "./chiffrement.ts";
import { creerFournisseur, FournisseurInconnu, type ClesMarchand } from "./fournisseurs.ts";

export const DELAI_CHARGE_MS = 15_000;
/** verify() aussi est borné : un fournisseur muet ne doit jamais bloquer la tâche périodique (revue). */
export const DELAI_VERIFY_MS = 10_000;

export type Cles = { marchands: Buffer; hmac: Buffer };

type LigneCompte = { fournisseur: string; cles: Buffer; webhook_id: string };

export class ServicePaiement {
  /** Livraison des webhooks du MockProvider (en interne, vers la route publique). */
  livreur: ((fournisseur: string, webhookId: string) => LivreurWebhook) | null = null;

  private readonly base: Base;
  private readonly cles: Cles;
  /** Adresse publique de l'API (WAKATNET_API_URL_PUBLIQUE) : URL de notification transmise à chaque paiement (MoneyFusion). */
  private readonly urlPublique: string | null;

  constructor(base: Base, cles: Cles, urlPublique: string | null = null) {
    this.base = base;
    this.cles = cles;
    this.urlPublique = urlPublique;
  }

  // ---------------------------------------------------------------- compte marchand
  chiffrerCles(tenantId: bigint, cles: ClesMarchand): Buffer {
    return chiffrer(this.cles.marchands, Buffer.from(JSON.stringify(cles)), `tenant:${tenantId}`);
  }

  private fournisseurDe(tenantId: bigint, l: { fournisseur: string; cles: Buffer; webhook_id?: string }): FournisseurPaiement {
    const cles = JSON.parse(dechiffrer(this.cles.marchands, l.cles, `tenant:${tenantId}`).toString("utf8")) as ClesMarchand;
    const livrer = this.livreur && l.webhook_id ? this.livreur(l.fournisseur, l.webhook_id) : null;
    const urls = this.urlPublique && l.webhook_id ? { webhook: `${this.urlPublique}/webhooks/${l.fournisseur}/${l.webhook_id}` } : {};
    return creerFournisseur(l.fournisseur, cles, livrer, urls);
  }

  async fournisseurDuProprietaire(tenantId: bigint): Promise<FournisseurPaiement | null> {
    const [l] = await this.base.$queryRaw<LigneCompte[]>`
      SELECT fournisseur, cles, webhook_id FROM app.compte_marchand_du_proprietaire(${tenantId})`;
    return l ? this.fournisseurDe(tenantId, l) : null;
  }

  // ---------------------------------------------------------------- création (portail)
  async creer(e: {
    sitePublic: string; planId: bigint; operateur: Operateur; numero: string; otp?: string;
    jetonAppareil: Buffer; soumission: string;
    /** Page de suivi de l'achat, sans la référence : `${urlRetour}${reference}…` (flux redirect, MoneyFusion). */
    urlRetour?: (reference: string) => string;
    /** Source (cleSource) : la garde du site compte par source (revue de sécurité M7, migration 0031). */
    source?: string;
    /** IP de la requête (ipComparable) : celle d'un routeur du site lui donne son budget propre (migration 0032). */
    ip?: string | null;
  }): Promise<
    | { statut: "cree" | "deja"; reference: string; statutPaiement: string; message?: string; urlPaiement?: string }
    | { statut: "site_inconnu" | "forfait_inconnu" | "vente_suspendue" | "sans_compte_marchand" | "numero_invalide" | "trop_de_demandes" }
  > {
    const numero = normaliserNumero(e.numero);
    if (numero === null) return { statut: "numero_invalide" };
    const reference = `wk_${randomBytes(16).toString("base64url")}`;
    const [r] = await this.base.$queryRaw<{ statut: string; reference: string | null; montant: bigint | null;
                                            tenant_id: bigint | null; statut_paiement: string | null }[]>`
      SELECT statut, reference, montant, tenant_id, statut_paiement
        FROM app.paiement_creer(${e.sitePublic}, ${e.planId}, ${e.operateur}, ${numero}, ${hmacNumero(this.cles.hmac, numero)},
                                ${masquerNumero(numero)}, ${e.jetonAppareil}, ${e.soumission}, ${reference}, ${e.source ?? "?"}, ${e.ip ?? null}::inet)`;
    if (r.statut !== "cree" && r.statut !== "deja") return { statut: r.statut as "site_inconnu" };
    if (r.statut === "deja") return { statut: "deja", reference: r.reference!, statutPaiement: r.statut_paiement! };

    let fournisseur: FournisseurPaiement | null;
    // Compte inutilisable ici (argent réel avant G-ARGENT, ADR 0024) : comme sans compte marchand, jamais une erreur 500.
    try { fournisseur = await this.fournisseurDuProprietaire(r.tenant_id!); } catch (e) {
      if (e instanceof FournisseurInconnu) return { statut: "sans_compte_marchand" };
      throw e;
    }
    if (fournisseur === null) return { statut: "sans_compte_marchand" };
    // Référence du fournisseur déterministe (si l'adaptateur la calcule) : notée AVANT charge(), dans
    // sa propre transaction validée (audit du 13/11/2026). Un callback sans clientReferenceId, arrivé après un charge()
    // resté sans réponse (paiement CREATED), retrouve ainsi son paiement. Si la note échoue, charge() n'est pas appelé :
    // aucun argent ne bouge, le paiement CREATED expirera.
    const prevue = referencePrevue(fournisseur, r.reference!);
    if (prevue !== null) {
      await this.base.$executeRaw`SELECT app.paiement_reference_fournisseur_noter(${r.reference!}, ${prevue})`;
    }
    try {
      const montant = Number(r.montant!);
      if (!Number.isSafeInteger(montant) || montant <= 0) throw new Error("montant du paiement hors des entiers sûrs (A1)");
      const res = await avecDelai(fournisseur.charge({
        reference: r.reference!, montant, devise: "XOF", operateur: e.operateur, numero, otp: e.otp,
        ...(e.urlRetour ? { urlRetour: e.urlRetour(r.reference!) } : {}),
      }), DELAI_CHARGE_MS);
      // Référence du fournisseur vide (rejeu) : rien n'est écrit, celle déjà notée reste. Pour MoneyFusion, c'est le
      // jeton : sans lui, verify() ne pourrait jamais lire le paiement ; il est noté avant que le client ne reçoive la page.
      const s = await this.transition(r.reference!, "PENDING", res.referenceFournisseur || null, null, null, "charge");
      // Migration 0060 : la base refuse PENDING à un paiement MoneyFusion créé il y a plus de 90 s (resté CREATED, sans
      // jeton) ; un paiement déjà expiré (ou autre) ne passe pas non plus. Hors PENDING, la page n'est JAMAIS remise :
      // sans jeton noté, ce paiement ne pourrait pas être vérifié, et le compte marchand a pu être remplacé (0054).
      // Relecture d'argent du 22/12 : le test « === CREATED » laissait passer un paiement déjà EXPIRED.
      if (s !== "PENDING") {
        return { statut: "cree", reference: r.reference!, statutPaiement: s,
                 message: "le service de paiement a répondu trop tard ; réessayez dans quelques minutes" };
      }
      return { statut: "cree", reference: r.reference!, statutPaiement: s, ...(res.urlPaiement ? { urlPaiement: res.urlPaiement } : {}) };
    } catch (err) {
      if (err instanceof PaiementRefuse) {
        const s = await this.transition(r.reference!, "FAILED", null, null, null, "charge");
        return { statut: "cree", reference: r.reference!, statutPaiement: s, message: "paiement refusé par l'opérateur" };
      }
      if (err instanceof FournisseurIndisponible || err instanceof DelaiDepasse) {
        // P8 : le paiement reste CREATED ; le rapprochement le reprendra ou l'expirera.
        return { statut: "cree", reference: r.reference!, statutPaiement: "CREATED",
                 message: "le service de paiement ne répond pas ; réessayez dans quelques minutes" };
      }
      throw err;
    }
  }

  private async transition(reference: string, vers: string, refF: string | null, montant: bigint | null,
                           devise: string | null, origine: string): Promise<string> {
    const [t] = await this.base.$queryRaw<{ s: string }[]>`
      SELECT app.paiement_transition(${reference}, ${vers}, ${refF}, ${montant}::bigint, ${devise}, ${origine}) AS s`;
    return t.s;
  }

  // ---------------------------------------------------------------- rapprochement (verify fait foi)
  /** Interroge le fournisseur et applique son verdict. Rend le statut résultant. */
  async rapprocher(reference: string, tenantId: bigint, fournisseur?: FournisseurPaiement, origine = "verify"): Promise<string> {
    const f = fournisseur ?? await this.fournisseurDuProprietaire(tenantId);
    if (f === null) return "sans_compte_marchand";
    // Référence du fournisseur notée au paiement : MoneyFusion ne se consulte que par elle (son jeton, ADR 0024).
    const [l] = await this.base.$queryRaw<{ r: string | null }[]>`
      SELECT app.paiement_reference_fournisseur_lire(${reference}, ${tenantId}) AS r`;
    const etat = await avecDelai(f.verify(reference, l?.r ?? undefined), DELAI_VERIFY_MS);
    if (etat.reference !== reference) throw new Error("verify : référence inattendue");
    if (etat.statut === "SUCCEEDED") {
      // A8 : montant du fournisseur normalisé en XOF entier ; illisible → MISMATCH (montant -1).
      let montant: bigint;
      try { montant = BigInt(versXof(etat.montant)); } catch { montant = -1n; }
      return this.transition(reference, "SUCCEEDED", etat.referenceFournisseur ?? null, montant, etat.devise, origine);
    }
    if (etat.statut === "FAILED") return this.transition(reference, "FAILED", etat.referenceFournisseur ?? null, null, null, origine);
    return this.transition(reference, "PENDING", etat.referenceFournisseur ?? null, null, null, origine);
  }

  // ---------------------------------------------------------------- webhook (route publique)
  async webhook(fournisseurId: string, webhookId: string, enTetes: Record<string, string | string[] | undefined>,
                corps: Buffer, requete?: RequeteWebhook): Promise<{ code: 200 | 400 | 401 | 404; corps: object }> {
    const [compte] = await this.base.$queryRaw<{ tenant_id: bigint; cles: Buffer }[]>`
      SELECT tenant_id, cles FROM app.compte_marchand_par_webhook(${fournisseurId}, ${webhookId})`;
    if (!compte) return { code: 404, corps: { erreur: "inconnu" } };
    const f = this.fournisseurDe(compte.tenant_id, { fournisseur: fournisseurId, cles: compte.cles, webhook_id: webhookId });
    let evt;
    try {
      evt = await f.parseWebhook(enTetes, corps, requete);
    } catch (e) {
      if (e instanceof SignatureInvalide) return { code: 401, corps: { erreur: "signature invalide" } };   // P5 : aucun effet
      throw e;
    }
    // Référence absente du callback : retrouvée par l'identifiant du fournisseur, pour ce propriétaire (ADR 0020).
    if (evt.reference === "" && evt.referenceFournisseur && evt.referenceFournisseur.length <= 128) {
      const [{ r }] = await this.base.$queryRaw<{ r: string | null }[]>`
        SELECT app.paiement_par_reference_fournisseur(${compte.tenant_id}, ${fournisseurId}, ${evt.referenceFournisseur}) AS r`;
      if (r === null) return { code: 200, corps: { ok: true, ignore: "paiement inconnu de ce compte" } };
      evt = { ...evt, reference: r };
    }
    // Valeurs du fournisseur bornées avant toute écriture : une valeur hors contrainte ne doit pas
    // devenir une erreur 500 (revue).
    if (evt.idEvenement.length < 1 || evt.idEvenement.length > 200 || !/^wk_[A-Za-z0-9_-]{22}$/.test(evt.reference)) {
      return { code: 400, corps: { erreur: "événement invalide" } };
    }
    // Relecture du 14/11/2026 (webhook MoneyFusion non signé) : rien n'est conservé pour un paiement inconnu de ce
    // compte (sinon des POST inventés rempliraient la base), ni pour un événement qui porte un AUTRE jeton que celui noté
    // pour ce paiement (sinon un faux événement occuperait la clé du vrai, dont le corps serait perdu, §10.1).
    const [p] = await this.base.$queryRaw<{ statut: string }[]>`
      SELECT statut FROM app.paiement_du_proprietaire(${evt.reference}, ${compte.tenant_id})`;
    if (!p) return { code: 200, corps: { ok: true, ignore: "paiement inconnu de ce compte" } };
    if (evt.referenceFournisseur) {
      const [n] = await this.base.$queryRaw<{ r: string | null }[]>`
        SELECT app.paiement_reference_fournisseur_lire(${evt.reference}, ${compte.tenant_id}) AS r`;
      if (n?.r && n.r !== evt.referenceFournisseur) return { code: 401, corps: { erreur: "événement incohérent" } };
    }
    // Vrai si l'événement est nouveau, faux s'il était déjà enregistré (même clé tenant, fournisseur, id_evenement : 0019).
    const [{ nouveau }] = await this.base.$queryRaw<{ nouveau: boolean }[]>`
      SELECT app.paiement_evenement(${fournisseurId}, ${evt.idEvenement}, ${compte.tenant_id}, ${evt.reference}, ${corps}) AS nouveau`;
    // Événement déjà reçu (revue du 21/12, N8) : aucun appel au fournisseur, quel que soit le statut. Sinon chaque POST d'un
    // double (non signé chez MoneyFusion, ADR 0024) relancerait verify() avec les clés du marchand. Rien n'est perdu : le
    // premier exemplaire a déclenché verify(), et s'il a échoué, le rapprochement périodique (paiements_a_verifier,
    // CREATED, PENDING, EXPIRED, FAILED, 24 h) reprend le paiement ; un changement d'état chez le fournisseur arrive sous
    // un autre identifiant (MoneyFusion : `event:tokenPay`).
    if (!nouveau) return { code: 200, corps: { ok: true, statut: p.statut, deja_recu: true } };
    // Événement nouveau sur un état final : aucun appel au fournisseur (relecture n° 8 de l'ADR 0022). FAILED et EXPIRED
    // restent vérifiés : un succès tardif délivre le ticket.
    if (["SUCCEEDED", "MISMATCH", "REFUNDED"].includes(p.statut)) return { code: 200, corps: { ok: true, statut: p.statut } };
    try {
      const statut = await this.rapprocher(evt.reference, compte.tenant_id, f, "webhook");
      return { code: 200, corps: { ok: true, statut } };
    } catch (e) {
      // Fournisseur muet, ou jeton pas encore noté (webhook arrivé pendant charge()) : rien ne change ; la tâche
      // périodique et les webhooks suivants reprendront le paiement.
      if (e instanceof FournisseurIndisponible || e instanceof DelaiDepasse) return { code: 200, corps: { ok: true, statut: p.statut, reessai: true } };
      throw e;
    }
  }
}

/** Référence du fournisseur connue avant charge(), si l'adaptateur la sait calculer (méthode facultative, hors du
 *  contrat FournisseurPaiement : aucun adaptateur actuel ne la fournit ; MoneyFusion rend son jeton à charge()). */
function referencePrevue(f: FournisseurPaiement, reference: string): string | null {
  const calcul = (f as Partial<{ referenceFournisseurPrevue(reference: string): string }>).referenceFournisseurPrevue;
  if (typeof calcul !== "function") return null;
  const v = calcul.call(f, reference);
  return typeof v === "string" && v.length >= 1 && v.length <= 128 ? v : null;
}

class DelaiDepasse extends Error {}

function avecDelai<T>(p: Promise<T>, ms: number): Promise<T> {
  let minuterie: NodeJS.Timeout;
  return Promise.race([
    p.finally(() => clearTimeout(minuterie)),
    new Promise<never>((_, rejeter) => { minuterie = setTimeout(() => rejeter(new DelaiDepasse("délai du fournisseur dépassé")), ms); }),
  ]);
}
