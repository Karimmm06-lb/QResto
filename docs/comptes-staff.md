# Comptes staff : rôles caisse et gérant

Procédure opérationnelle pour créer un compte de caisse et poser les rôles.
À suivre après la migration `0013_roles_caisse_gerant.sql`.

> **Pourquoi cette page existe.** La migration `0013` met la barrière en place
> mais ne l'active pour personne : un rôle absent vaut `gerant`, afin que les
> comptes antérieurs continuent de fonctionner. La séparation ne devient réelle
> qu'une fois les rôles posés à la main, ci-dessous.

---

## Ce que chaque rôle peut faire

| | `gerant` | `caisse` |
|---|---|---|
| Écrans accessibles | caisse + gérant + QR | caisse seule |
| Recevoir, imprimer, encaisser | oui | oui |
| Changer un statut, annuler, clôturer la journée | oui | oui |
| Basculer la disponibilité d'un plat | oui | oui |
| Modifier les prix, la carte, les zones, les QR | oui | **non** |
| Lire le chiffre d'affaires et le journal d'audit | oui | **non** |

La bascule de disponibilité reste ouverte à la caisse volontairement : c'est
l'action la plus fréquente en service (« on n'a plus de bruschetta ») et elle
ne touche à aucun prix. Elle passe par la policy `caisse_bascule_dispo`.

Le journal d'audit reste lisible en direct par la caisse (policy
`caisse_lit_audit`), parce qu'il alimente son écran d'audit. Seule la lecture
*historique* via `journal_audit_gerant()` est réservée au gérant.

---

## Où vit le rôle

Dans `app_metadata.role` du compte Supabase Auth — **jamais** dans
`user_metadata`, que l'utilisateur peut modifier lui-même.

```
app_metadata = {
  "restaurant_id": "<uuid du restaurant>",   // cloisonne ENTRE restaurants
  "role": "gerant" | "caisse"                // cloisonne DANS un restaurant
}
```

Les deux rôles restent le rôle PostgreSQL `authenticated`. La distinction se
fait dans les procédures `security definer`, via `mon_role()` et
`exiger_gerant()` — voir [D35](decisions.md#d35).

---

## La procédure

### 1. Donner son rôle au compte gérant existant

À faire **avant** de créer le compte de caisse, pour ne pas se retrouver avec
un seul compte et un doute sur lequel est lequel.

Dashboard Supabase → *Authentication* → le compte → *Raw app meta data* →
ajouter `"role": "gerant"` à côté du `restaurant_id` déjà présent.

En ligne de commande, avec la clé de service. **Ne jamais écrire cette clé
dans un fichier du dépôt** — passez-la par l'environnement :

```sh
export SUPABASE_URL='https://wrfckmajjzqeaejirisf.supabase.co'
export SERVICE_KEY='...'          # Settings → API → service_role. Secret.
export RESTO_ID='...'             # select id from restaurants;
export USER_ID='...'              # id du compte gérant

curl -sS -X PUT "$SUPABASE_URL/auth/v1/admin/users/$USER_ID" \
  -H "apikey: $SERVICE_KEY" \
  -H "Authorization: Bearer $SERVICE_KEY" \
  -H 'Content-Type: application/json' \
  -d "{\"app_metadata\":{\"restaurant_id\":\"$RESTO_ID\",\"role\":\"gerant\"}}"
```

`app_metadata` est **remplacé**, pas fusionné : renseignez toujours
`restaurant_id` en même temps, sinon le compte perd son restaurant et plus
rien ne fonctionne.

### 2. Créer le compte de caisse

Dashboard → *Authentication* → *Add user* → cocher *Auto Confirm User*, puis
renseigner le *Raw app meta data*.

```sh
curl -sS -X POST "$SUPABASE_URL/auth/v1/admin/users" \
  -H "apikey: $SERVICE_KEY" \
  -H "Authorization: Bearer $SERVICE_KEY" \
  -H 'Content-Type: application/json' \
  -d "{
        \"email\": \"caisse@qresto.dz\",
        \"password\": \"<mot de passe choisi par le restaurateur>\",
        \"email_confirm\": true,
        \"app_metadata\": {\"restaurant_id\": \"$RESTO_ID\", \"role\": \"caisse\"}
      }"
```

Laissez le restaurateur choisir le mot de passe lui-même, et ne le faites pas
transiter par un canal que vous conservez.

### 3. Reconnecter les deux comptes

**C'est l'étape qu'on oublie, et sans elle rien ne change.** Le claim `role`
n'entre dans le jeton qu'à l'émission d'un nouveau JWT. Un compte déjà
connecté garde son ancien jeton jusqu'à expiration.

Sur chaque poste : se déconnecter, puis se reconnecter.

---

## Vérifier que ça marche

### Côté base

Aucune procédure gérant ne doit être exécutable par `anon`. Cette requête doit
renvoyer **zéro ligne** :

```sql
select p.proname
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public' and p.prokind = 'f'
  and has_function_privilege('anon', p.oid, 'execute')
  and p.proname in ('creer_categorie','editer_categorie','supprimer_categorie',
                    'creer_plat','editer_plat','archiver_plat','restaurer_plat',
                    'creer_variante','editer_variante','supprimer_variante',
                    'creer_table','basculer_table','regenerer_qr_table',
                    'creer_zone','editer_zone','supprimer_zone',
                    'editer_restaurant','historique_commandes','journal_audit_gerant');
```

Et les 19 procédures doivent porter la garde — doit renvoyer `19` :

```sql
select count(*)
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public' and p.prokind = 'f'
  and p.proname <> 'exiger_gerant'
  and pg_get_functiondef(p.oid) ilike '%exiger_gerant()%';
```

### Côté application

| Avec le compte… | Attendu |
|---|---|
| `gerant` sur `/admin` | le panel s'ouvre, un prix se modifie |
| `gerant` sur `/qr` | la planche de QR s'affiche |
| `caisse` sur `/caisse` | les commandes arrivent, l'impression et l'encaissement marchent |
| `caisse` sur `/admin` | message « Ce compte est un compte de caisse… » |
| `caisse` sur `/qr` | message équivalent |

Le test qui compte vraiment est le dernier chemin côté base : même en
contournant le front, une procédure gérant appelée avec un jeton `caisse`
doit échouer en `42501`. Le test du navigateur ne vérifie que le confort.

### Non-régression publique

La migration `0012` resserre les droits de `anon`. Après toute reprise de ces
droits, revérifiez les deux chemins anonymes :

- la vitrine : `/resto?r=<slug>` affiche la carte et les coordonnées
- le scan de QR : `/resto?t=<qr_token>` affiche « Bienvenue à votre table N° … »

---

## Revenir en arrière

La garde se neutralise sans toucher aux 19 procédures, en rendant `mon_role()`
systématiquement `gerant` :

```sql
create or replace function mon_role()
returns text language sql stable security invoker set search_path = public as $$
  select 'gerant'::text;
$$;
```

Tout le monde redevient gérant, comme avant `0013`. Les droits posés par
`0012` ne sont pas affectés : ils restent souhaitables dans tous les cas.

---

## Le piège à connaître

Supabase pose des `alter default privileges` qui accordent `execute` à `anon`,
`authenticated` et `service_role` sur **toute** fonction créée dans `public`.
Une nouvelle procédure gérant est donc appelable par un visiteur anonyme dès
sa création, et `revoke ... from public` ne suffit pas : `anon` possède un
grant explicite, distinct de `PUBLIC`.

Toute nouvelle procédure réservée au gérant doit donc porter, dans sa
migration :

```sql
revoke execute on function public.ma_procedure(...) from public, anon;
grant  execute on function public.ma_procedure(...) to authenticated;
```

et appeler `perform exiger_gerant();` en première instruction. Voir
[D36](decisions.md#d36).
