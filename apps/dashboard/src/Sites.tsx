import { useRef, useState, type FormEvent } from "react";
import { envoyer, lire, type Moi, type Routeur, type Site } from "./api.ts";
import { dateHeure } from "./format.ts";
import { Alerte, Chargement, Champ, Ecran, Info, useAction, useCharge } from "./ui.tsx";

type Commande = { commande: string; expire_le: string };

/** Revue du 21/12 : chaque commande obtenue compte dans le quota de routeurs tant qu'elle n'a pas expiré (30 min,
 *  migration 0033). Celle d'un site est gardée en mémoire de l'onglet (jamais dans le stockage du navigateur : elle
 *  porte un jeton à usage unique) et réaffichée tant qu'elle est valable, au lieu d'en créer une nouvelle. */
const commandes = new Map<string, Commande>();
const valable = (c: Commande | undefined): c is Commande => c !== undefined && new Date(c.expire_le).getTime() > Date.now();

function SiteLigne({ site }: { site: Site }) {
  const [cmd, setCmd] = useState<Commande | null>(() => {
    const c = commandes.get(site.id);
    return valable(c) ? c : null;
  });
  const enCours = useRef(false);
  const { erreur, info, lancer, occupe } = useAction();
  const obtenir = (nouvelle: boolean) => {
    const c = commandes.get(site.id);
    if (!nouvelle && valable(c)) { setCmd(c); return; }       // aucune création : la commande affichée vaut encore
    if (enCours.current) return;                              // double clic avant le rendu du bouton désactivé
    enCours.current = true;
    void lancer(async () => {
      try {
        const n = await envoyer<Commande>(`/v1/sites/${site.id}/enrollments`);
        commandes.set(site.id, n);
        setCmd(n);
      } finally {
        enCours.current = false;
      }
    });
  };
  const copier = () => void lancer(async () => {
    if (!cmd) return;
    await navigator.clipboard.writeText(cmd.commande);
    return "Commande copiée.";
  });
  const affichee = cmd && valable(cmd) ? cmd : null;
  return (
    <li className="carte">
      <h3>{site.nom}</h3>
      <p className="ligne">
        <button type="button" onClick={() => obtenir(false)} disabled={occupe}>Raccorder un routeur</button>
        <a className="bouton" href={`/v1/sites/${site.id}/redirection.html`} download="login.html">Page de connexion du hotspot</a>
      </p>
      <Alerte message={erreur} />
      {affichee ? (
        <>
          <p>Collez cette commande dans le terminal de votre routeur MikroTik. Elle expire le {dateHeure(affichee.expire_le)} (heure du Burkina) et ne sert qu'une fois.</p>
          <pre tabIndex={0}>{affichee.commande}</pre>
          <p className="ligne">
            <button type="button" onClick={copier}>Copier</button>
            <button type="button" className="secondaire" onClick={() => obtenir(true)} disabled={occupe}>Nouvelle commande</button>
          </p>
          <p className="aide">Une nouvelle commande ne sert que pour un second routeur ou si celle-ci a déjà servi : tant qu'elle n'a pas expiré, chaque commande compte dans votre quota de routeurs.</p>
        </>
      ) : null}
      <Info message={info} />
    </li>
  );
}

function RouteurLigne({ r, site, apres }: { r: Routeur; site: string; apres: () => void }) {
  const [confirme, setConfirme] = useState(false);
  const { erreur, lancer, occupe } = useAction();
  const revoquer = () => void lancer(async () => { await envoyer(`/v1/routers/${r.id}/revoke`); setConfirme(false); apres(); });
  return (
    <tr>
      <th scope="row">{r.nom}</th>
      <td>{site}</td>
      <td>{r.actif ? "Actif" : "Révoqué"}</td>
      <td>{dateHeure(r.enrole_le)}</td>
      <td>
        <div className="ligne">
          <a href={`/v1/routers/${r.id}/uninstall.rsc`} download>Script de désinstallation</a>
          {r.actif && !confirme ? <button type="button" className="danger" onClick={() => setConfirme(true)}>Révoquer</button> : null}
        </div>
        {confirme ? (
          <div className="ligne">
            <span>Ce routeur ne pourra plus vendre. Action définitive.</span>
            <button type="button" className="danger" onClick={revoquer} disabled={occupe}>Confirmer la révocation</button>
            <button type="button" className="secondaire" onClick={() => setConfirme(false)}>Annuler</button>
          </div>
        ) : null}
        <Alerte message={erreur} />
      </td>
    </tr>
  );
}

/** Revue de sécurité M4 (ADR 0017) : sans adresse vérifiée, le raccordement d'un routeur est refusé. */
function AdresseNonVerifiee() {
  const { erreur, info, lancer, occupe } = useAction();
  const renvoyer = () => void lancer(async () => {
    await envoyer("/v1/verification/envoyer");
    return "Lien envoyé : ouvrez l'e-mail, puis cliquez sur « Confirmer mon adresse ».";
  });
  return (
    <div className="carte" role="region" aria-labelledby="titre-verification">
      <h2 id="titre-verification">Adresse e-mail à confirmer</h2>
      <p>Tant que votre adresse n'est pas confirmée, vous ne pouvez pas raccorder de routeur. Ouvrez le lien reçu par e-mail,
        ou demandez la validation de votre compte à Telecom Universel.</p>
      <button type="button" className="secondaire" onClick={renvoyer} disabled={occupe}>Renvoyer le lien</button>
      <Alerte message={erreur} />
      <Info message={info} />
    </div>
  );
}

export function Sites({ moi }: { moi: Moi }) {
  const [nom, setNom] = useState("");
  const sites = useCharge(() => lire<Site[]>("/v1/sites"));
  const routeurs = useCharge(() => lire<Routeur[]>("/v1/routers"));
  const { erreur, info, lancer, occupe } = useAction();
  const ajouter = (e: FormEvent) => {
    e.preventDefault();
    void lancer(async () => { await envoyer("/v1/sites", { nom }); setNom(""); sites.recharger(); return "Site ajouté."; });
  };
  const nomSite = (id: string) => sites.donnees?.find((s) => s.id === id)?.nom ?? `Site ${id}`;
  return (
    <Ecran titre="Sites et routeurs">
      {!moi.email_verifie ? <AdresseNonVerifiee /> : null}
      <form onSubmit={ajouter} className="carte ligne">
        <Champ libelle="Nom du site" valeur={nom} onChange={setNom} requis />
        <button type="submit" disabled={occupe}>Ajouter le site</button>
      </form>
      <Alerte message={erreur ?? sites.erreur} />
      <Chargement actif={sites.chargement} />
      <Info message={info} />
      <section aria-labelledby="titre-sites">
        <h2 id="titre-sites">Vos sites</h2>
        {sites.donnees && sites.donnees.length === 0 ? <p>Aucun site pour l'instant. Ajoutez votre premier site ci-dessus.</p> : null}
        <ul className="liste">{sites.donnees?.map((s) => <SiteLigne key={s.id} site={s} />)}</ul>
      </section>
      <section aria-labelledby="titre-routeurs">
        <h2 id="titre-routeurs">Vos routeurs</h2>
        <Alerte message={routeurs.erreur} />
        <Chargement actif={routeurs.chargement} />
        {routeurs.donnees && routeurs.donnees.length === 0 ? <p>Aucun routeur raccordé.</p> : null}
        {routeurs.donnees && routeurs.donnees.length > 0 ? (
          <table>
            <caption>Routeurs raccordés</caption>
            <thead><tr><th scope="col">Routeur</th><th scope="col">Site</th><th scope="col">État</th><th scope="col">Raccordé le</th><th scope="col">Actions</th></tr></thead>
            <tbody>{routeurs.donnees.map((r) => <RouteurLigne key={r.id} r={r} site={nomSite(r.site_id)} apres={routeurs.recharger} />)}</tbody>
          </table>
        ) : null}
      </section>
    </Ecran>
  );
}
