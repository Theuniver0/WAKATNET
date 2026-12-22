import { useState } from "react";
import { envoyer, lire, modifier, type Proprietaire } from "./api.ts";
import { franc } from "./format.ts";
import { Alerte, Chargement, Champ, Ecran, Info, useAction, useCharge } from "./ui.tsx";

function Ligne({ p, apres }: { p: Proprietaire; apres: () => void }) {
  const [montant, setMontant] = useState("");
  const [reference, setReference] = useState("");
  const [quota, setQuota] = useState(String(p.quota_routeurs));
  const [lien, setLien] = useState<string | null>(null);
  const { erreur, info, lancer, occupe } = useAction();
  // Revue de sécurité M4 (ADR 0017) : quota d'enrôlement et validation de l'adresse du propriétaire.
  const regler = () => void lancer(async () => {
    const q = Number(quota);
    if (!Number.isInteger(q) || q < 0 || q > 10_000) throw new Error("Quota : un nombre entier de 0 à 10 000.");
    await modifier(`/admin/v1/proprietaires/${p.id}/acces`, { quota_routeurs: q });
    apres();
    return "Quota enregistré.";
  });
  // F2 (migration 0043) : la validation rend un lien de confirmation, à remettre au propriétaire APRÈS avoir vérifié son
  // identité ; il y choisit son mot de passe. Le lien n'est affiché qu'ici, une fois.
  const valider = () => void lancer(async () => {
    const r = await modifier<{ lien_confirmation: string | null }>(`/admin/v1/proprietaires/${p.id}/acces`, { valider_email: true });
    setLien(r.lien_confirmation);
    return r.lien_confirmation
      ? "Compte validé. Remettez ce lien au propriétaire après avoir vérifié son identité : il y choisira son mot de passe."
      : "Compte validé ; aucune adresse en attente de confirmation.";
  });
  const recharger = () => void lancer(async () => {
    const m = Number(montant);
    if (!Number.isInteger(m) || m < 1) throw new Error("Montant : un nombre entier de francs.");
    await envoyer(`/admin/v1/proprietaires/${p.id}/recharges`, { montant_xof: m, reference: reference.trim() });
    setMontant(""); setReference(""); apres();
    return "Crédits rechargés.";
  });
  // Revue du 21/12 : la suspension se confirme, comme la révocation d'un routeur (Sites.tsx) ; la réactivation non.
  const [confirme, setConfirme] = useState(false);
  const suspendre = () => void lancer(async () => {
    await modifier(`/admin/v1/proprietaires/${p.id}`, { suspendu: !p.suspendu });
    setConfirme(false);
    apres();
    return p.suspendu ? "Propriétaire réactivé." : "Propriétaire suspendu.";
  });
  return (
    <tr>
      <th scope="row">{p.nom}</th>
      <td>{p.suspendu ? "Suspendu" : "Actif"}</td>
      <td className="montant">{franc(p.solde_credits_xof)}</td>
      <td className="montant">{franc(p.ventes_en_ligne_xof)}</td>
      <td className="montant">{franc(p.commissions_xof)}</td>
      <td>{p.email_verifie ? "Vérifiée" : "Non vérifiée"}</td>
      <td>{p.routeurs_enroles} / {p.quota_routeurs}</td>
      <td>
        <div className="grille-ligne">
          <Champ libelle="Montant à recharger (F)" type="number" min={1} valeur={montant} onChange={setMontant} inputMode="numeric" />
          <Champ libelle="Référence du reçu" valeur={reference} onChange={setReference} />
          <button type="button" onClick={recharger} disabled={occupe}>Recharger</button>
          {p.suspendu
            ? <button type="button" className="secondaire" onClick={suspendre} disabled={occupe}>Réactiver</button>
            : !confirme ? <button type="button" className="danger" onClick={() => setConfirme(true)} disabled={occupe}>Suspendre</button> : null}
        </div>
        {!p.suspendu && confirme ? (
          <div className="ligne">
            <span>Ses accès et ceux de son équipe sont aussitôt coupés, et ses ventes en ligne refusées.</span>
            <button type="button" className="danger" onClick={suspendre} disabled={occupe}>Confirmer la suspension</button>
            <button type="button" className="secondaire" onClick={() => setConfirme(false)}>Annuler</button>
          </div>
        ) : null}
        <div className="grille-ligne">
          <Champ libelle="Quota de routeurs" type="number" min={0} max={10000} valeur={quota} onChange={setQuota} inputMode="numeric" />
          <button type="button" className="secondaire" onClick={regler} disabled={occupe}>Enregistrer le quota</button>
          {!p.email_verifie ? <button type="button" onClick={valider} disabled={occupe}>Valider l'adresse</button> : null}
        </div>
        {lien ? <p className="aide">Lien de confirmation (7 jours, usage unique) : <code>{lien}</code></p> : null}
        <Alerte message={erreur} />
        <Info message={info} />
      </td>
    </tr>
  );
}

export function Admin() {
  const liste = useCharge(() => lire<Proprietaire[]>("/admin/v1/proprietaires"));
  return (
    <Ecran titre="Administration">
      <Alerte message={liste.erreur} />
      <Chargement actif={liste.chargement} />
      {liste.donnees && liste.donnees.length === 0 ? <p>Aucun propriétaire.</p> : null}
      {liste.donnees && liste.donnees.length > 0 ? (
        <table>
          <caption>Propriétaires (mois en cours)</caption>
          <thead>
            <tr><th scope="col">Propriétaire</th><th scope="col">État</th><th scope="col">Solde de crédits</th><th scope="col">Ventes en ligne</th><th scope="col">Commissions</th><th scope="col">Adresse e-mail</th><th scope="col">Routeurs / quota</th><th scope="col">Actions</th></tr>
          </thead>
          <tbody>{liste.donnees.map((p) => <Ligne key={p.id} p={p} apres={liste.recharger} />)}</tbody>
        </table>
      ) : null}
    </Ecran>
  );
}
