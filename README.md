# Motrésor : mise en ligne

Le site est un dossier statique (`index.html`, `config.js`) qui parle à Supabase. Supabase gère les comptes (email + mot de passe, Google), la base de données et toutes les règles du jeu : tirages, recharge des boosters, brûlage, enchères et échanges sont exécutés par le serveur, un joueur ne peut pas tricher depuis son navigateur.

Compter 30 à 45 minutes la première fois.

## 1. Créer la base (Supabase)

1. Sur supabase.com, crée un projet `motresor` (région Paris si proposée, sinon Francfort).
2. Menu **SQL Editor** > **New query** : colle tout le contenu de `supabase/01_schema.sql`, puis **Run**.
3. Charge les 12 000 mots et leurs tirages dans la table `words` (fichier `02_words.sql`, fourni à part car trop lourd pour le dépôt), puis vérifie dans **Table Editor** que la table contient 12 000 lignes.

Le schéma peut être relancé sans risque : rien n'est effacé. Le site lit la liste des mots dans la base (fonction `words_list`).

## 2. Brancher le site sur la base

Dans Supabase, bouton **Connect** (ou **Settings > API Keys**) : récupère l'URL du projet et la clé **publishable** (`sb_publishable_...`), puis remplis `config.js` :

```js
window.MOTRESOR_CONFIG = {
  url: 'https://abcdefgh.supabase.co',
  key: 'sb_publishable_...'
};
```

La clé publishable est faite pour être publique. Ne mets jamais la clé secrète (`sb_secret_...`) dans le site.

## 3. Mettre le site en ligne (Vercel)

1. Mets le dossier dans un dépôt GitHub (par exemple `motresor`).
2. Sur vercel.com, connecte-toi avec GitHub, **Add New > Project**, importe le dépôt.
3. Framework : **Other**, pas de commande de build, dossier racine du dépôt. **Deploy**.
4. Note l'adresse obtenue, par exemple `https://motresor.vercel.app`.

À chaque modification poussée sur GitHub, Vercel remet le site à jour tout seul.

## 4. Régler la connexion

Dans Supabase, **Authentication > URL Configuration** :

- **Site URL** : l'adresse du site (`https://motresor.vercel.app`).
- **Redirect URLs** : ajoute la même adresse.

Sans ce réglage, les liens de confirmation et de mot de passe oublié renvoient au mauvais endroit.

### Emails

La connexion par email marche dès le départ, avec confirmation de l'adresse à l'inscription. L'envoi d'emails fourni par Supabase est limité à quelques messages par heure : suffisant pour tester, pas pour un lancement. Avant d'ouvrir au public, branche un service d'envoi (Resend, Brevo…) dans **Authentication > Emails > SMTP Settings**, et traduis les modèles d'email en français au même endroit.

### Google

1. Sur console.cloud.google.com, crée un projet `Motrésor`.
2. **APIs & Services > OAuth consent screen** : type « External », nom de l'application `Motrésor`, ton email de contact.
3. **APIs & Services > Credentials > Create credentials > OAuth client ID** :
   - type **Web application** ;
   - **Authorized JavaScript origins** : l'adresse du site ;
   - **Authorized redirect URIs** : l'adresse de rappel affichée dans Supabase, sur la page **Authentication > Providers > Google** (de la forme `https://abcdefgh.supabase.co/auth/v1/callback`).
4. Copie le **Client ID** et le **Client Secret** dans Supabase, page **Authentication > Providers > Google**, active Google et enregistre.

## 5. Réglages utiles

- **Boosters illimités pour tester** : dans **Table Editor > profiles**, passe `is_admin` à `true` sur ton compte.
- **Clôture automatique des enchères** : les enchères terminées sont clôturées dès qu'un joueur a le site ouvert. Pour qu'elles le soient même quand personne n'est connecté, active l'extension `pg_cron` (**Database > Extensions**), puis lance dans le SQL Editor :

```sql
select cron.schedule('motresor-encheres', '* * * * *', 'select public.settle_auctions()');
```

- **Temps réel** : le schéma ajoute les tables à la publication `supabase_realtime`. Si les autres joueurs n'apparaissent pas en direct, vérifie dans **Database > Publications** que `copies`, `listings`, `offers`, `profiles`, `activity` et `words` y figurent.

## Contenu du dossier

| Fichier | Rôle |
|---|---|
| `index.html` | le jeu |
| `config.js` | adresse et clé publique du projet Supabase |
| `supabase/01_schema.sql` | tables, sécurité, fonctions du jeu |
| `vercel.json` | réglage de l'hébergement |

## Statistiques de visite

Vercel > projet motresor > Analytics : visiteurs, pages vues, appareils, pays. Chaque onglet du jeu a sa propre adresse (/collection, /dico, /marche, /amis, /compte, /regles), ce qui permet de voir les onglets les plus consultés.
