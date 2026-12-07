-- 0012 — Récupération des procédures du panel gérant
--
-- Pourquoi ce fichier existe
-- --------------------------
-- Le commit 3049220 (« Panel gérant complet ») a livré le front du panel
-- gérant, mais les 21 procédures qu'il appelle ont été créées à la main dans
-- l'interface Supabase et n'ont jamais été écrites en migration. Le README
-- affirme que la base se reconstruit depuis `supabase/migrations/` : c'était
-- faux jusqu'à ce fichier. Une perte du projet Supabase aurait emporté tout
-- le panel gérant.
--
-- Ces définitions ont été relues depuis la base de production le 2026-12-07
-- via `pg_get_functiondef`, et sont reproduites telles quelles. Appliquer
-- cette migration sur la base actuelle ne change donc aucun comportement :
-- c'est un `create or replace` à l'identique.
--
-- Les fonctions n'étaient pas la seule dérive : neuf colonnes manquaient aussi
-- aux migrations. Elles sont rapatriées par `0009b`, qui doit tourner avant
-- `0010`. Sans elle, ce fichier échoue sur « column r.slogan does not exist ».
--
-- Une seule chose n'est PAS une copie de la production : les droits.
-- ------------------------------------------------------------------
-- Les ACL ont été relues en production le 2026-12-07 via `aclexplode`. État
-- constaté : les 19 procédures gérant sont `security definer` ET exécutables
-- par `public` **et** par `anon`, ce dernier par un grant explicite — Supabase
-- pose des `default privileges` qui accordent `execute` à `anon`,
-- `authenticated` et `service_role` sur toute fonction créée dans `public`.
-- C'est pourquoi les `revoke` ci-dessous visent `public, anon` et non `public`
-- seul : révoquer `public` laisserait le grant explicite de `anon` intact, et
-- ne fermerait donc rien.
--
-- Le cloisonnement tenant tenait malgré tout : ces 19 fonctions filtrent
-- toutes sur `mon_restaurant()`, qui vaut `null` pour un appelant anonyme.
-- Appelée en tant que `anon`, `historique_commandes` renvoie `[]`. Le défaut
-- est donc une absence de défense en profondeur, pas une fuite constatée.
--
-- Les droits posés en fin de fichier sont délibérément plus stricts que l'état
-- de production, dans l'esprit de la migration 0002 :
--   · `vitrine` et `contexte_table` restent ouvertes à `anon` — la vitrine et
--     le scan d'un QR sont anonymes par conception ;
--   · les 19 autres passent à `authenticated` seulement.
-- APRÈS APPLICATION, tester la vitrine publique et un scan de QR : ce sont
-- les deux seuls parcours que ce resserrage pourrait casser.
--
-- La séparation caisse / gérant arrive juste après, en 0013.

begin;

-- ---------------------------------------------------------------------------
-- Lecture publique : vitrine et contexte de table
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.contexte_table(p_qr_token uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
           'restaurant_id', r.id,
           'restaurant',    r.nom,
           'ville',         r.ville,
           'table_numero',  t.numero,
           'eta_active',    r.eta_active)
  from tables_resto t
  join restaurants r on r.id = t.restaurant_id
  where t.qr_token = p_qr_token and t.active;
$function$;

CREATE OR REPLACE FUNCTION public.vitrine(p_slug text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'nom', r.nom, 'slogan', r.slogan, 'ville', r.ville, 'adresse', r.adresse,
    'telephone', r.telephone, 'horaires', r.horaires,
    'facebook', r.facebook, 'instagram', r.instagram,
    'emporter_actif', r.emporter_actif,
    'livraison_active', r.livraison_active,
    'delai_min_minutes', r.delai_min_minutes,
    'zones', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'id', z.id, 'nom', z.nom, 'frais', z.frais, 'minimum', z.minimum)
             order by z.ordre), '[]'::jsonb)
      from zones_livraison z where z.restaurant_id = r.id and z.active),
    'carte', (
      select coalesce(jsonb_agg(cat order by (cat->>'ordre')::int), '[]'::jsonb)
      from (
        select jsonb_build_object(
                 'nom_fr', c.nom_fr, 'nom_ar', c.nom_ar, 'nom_en', c.nom_en,
                 'ordre', c.ordre,
                 'plats', (
                   select coalesce(jsonb_agg(jsonb_build_object(
                            'nom_fr', p.nom_fr, 'nom_ar', p.nom_ar, 'nom_en', p.nom_en,
                            'desc_fr', p.desc_fr, 'desc_ar', p.desc_ar, 'desc_en', p.desc_en,
                            'disponible', p.disponible, 'livrable', p.livrable,
                            'prix', (select jsonb_agg(jsonb_build_object(
                                       'id', v.id,
                                       'libelle_fr', v.libelle_fr,
                                       'libelle_ar', v.libelle_ar,
                                       'libelle_en', v.libelle_en,
                                       'montant', v.prix)
                                     order by v.ordre)
                                     from variantes_plat v where v.plat_id = p.id)
                          ) order by p.ordre), '[]'::jsonb)
                   from plats p
                   where p.categorie_id = c.id and not p.archive and not p.est_supplement)
               ) as cat
        from categories c where c.restaurant_id = r.id
      ) s)
  )
  from restaurants r
  where r.slug = p_slug and r.vitrine_active;
$function$;

-- ---------------------------------------------------------------------------
-- Carte : catégories
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.creer_categorie(p_nom_fr text, p_nom_ar text DEFAULT NULL::text, p_nom_en text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid; v_id uuid; v_ordre int;
begin
  v_resto := mon_restaurant();
  if v_resto is null then raise exception 'Interdit' using errcode='42501'; end if;
  if coalesce(trim(p_nom_fr),'') = '' then raise exception 'Nom obligatoire' using errcode='22023'; end if;
  select coalesce(max(ordre), 0) + 1 into v_ordre from categories where restaurant_id = v_resto;
  insert into categories (restaurant_id, nom_fr, nom_ar, nom_en, ordre)
  values (v_resto, trim(p_nom_fr), nullif(trim(p_nom_ar),''), nullif(trim(p_nom_en),''), v_ordre)
  returning id into v_id;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'categorie_creee', jsonb_build_object('id', v_id, 'nom', p_nom_fr), auth.uid());
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.editer_categorie(p_id uuid, p_nom_fr text DEFAULT NULL::text, p_nom_ar text DEFAULT NULL::text, p_nom_en text DEFAULT NULL::text, p_ordre integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update categories set
    nom_fr = coalesce(p_nom_fr, nom_fr),
    nom_ar = coalesce(p_nom_ar, nom_ar),
    nom_en = coalesce(p_nom_en, nom_en),
    ordre = coalesce(p_ordre, ordre)
  where id = p_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Catégorie introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'categorie_editee', jsonb_build_object('id', p_id), auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.supprimer_categorie(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_reste int;
begin
  select count(*) into v_reste from plats where categorie_id = p_id and not archive;
  if v_reste > 0 then raise exception 'Catégorie non vide (% plats actifs)', v_reste using errcode='22023'; end if;
  delete from categories where id = p_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Catégorie introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'categorie_supprimee', jsonb_build_object('id', p_id), auth.uid());
end $function$;

-- ---------------------------------------------------------------------------
-- Carte : plats
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.creer_plat(p_categorie_id uuid, p_nom_fr text, p_prix numeric, p_desc_fr text DEFAULT NULL::text, p_livrable boolean DEFAULT true)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid; v_plat uuid; v_ordre int;
begin
  v_resto := mon_restaurant();
  if v_resto is null then raise exception 'Interdit' using errcode='42501'; end if;
  perform 1 from categories where id = p_categorie_id and restaurant_id = v_resto;
  if not found then raise exception 'Catégorie introuvable' using errcode='P0002'; end if;
  if coalesce(trim(p_nom_fr),'') = '' then raise exception 'Nom obligatoire' using errcode='22023'; end if;
  if p_prix < 0 then raise exception 'Prix invalide' using errcode='22023'; end if;

  select coalesce(max(ordre), 0) + 1 into v_ordre
    from plats where categorie_id = p_categorie_id;

  insert into plats (restaurant_id, categorie_id, nom_fr, desc_fr, livrable, ordre)
  values (v_resto, p_categorie_id, trim(p_nom_fr), nullif(trim(p_desc_fr),''), p_livrable, v_ordre)
  returning id into v_plat;

  insert into variantes_plat (plat_id, libelle_fr, prix, ordre)
  values (v_plat, 'Standard', p_prix, 0);

  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'plat_cree', jsonb_build_object('plat_id', v_plat, 'nom', p_nom_fr, 'prix', p_prix), auth.uid());
  return v_plat;
end $function$;

CREATE OR REPLACE FUNCTION public.editer_plat(p_plat_id uuid, p_nom_fr text DEFAULT NULL::text, p_nom_ar text DEFAULT NULL::text, p_nom_en text DEFAULT NULL::text, p_desc_fr text DEFAULT NULL::text, p_desc_ar text DEFAULT NULL::text, p_desc_en text DEFAULT NULL::text, p_livrable boolean DEFAULT NULL::boolean, p_ordre integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update plats set
    nom_fr = coalesce(p_nom_fr, nom_fr),
    nom_ar = coalesce(p_nom_ar, nom_ar),
    nom_en = coalesce(p_nom_en, nom_en),
    desc_fr = coalesce(p_desc_fr, desc_fr),
    desc_ar = coalesce(p_desc_ar, desc_ar),
    desc_en = coalesce(p_desc_en, desc_en),
    livrable = coalesce(p_livrable, livrable),
    ordre = coalesce(p_ordre, ordre)
  where id = p_plat_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Plat introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'plat_edite',
          jsonb_build_object('plat_id', p_plat_id, 'nom', coalesce(p_nom_fr,'-')),
          auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.archiver_plat(p_plat_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update plats set archive = true
   where id = p_plat_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Plat introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'plat_archive', jsonb_build_object('plat_id', p_plat_id), auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.restaurer_plat(p_plat_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update plats set archive = false
   where id = p_plat_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Plat introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'plat_restaure', jsonb_build_object('plat_id', p_plat_id), auth.uid());
end $function$;

-- ---------------------------------------------------------------------------
-- Carte : variantes (les prix vivent ici)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.creer_variante(p_plat_id uuid, p_libelle_fr text, p_prix numeric)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid; v_id uuid; v_ordre int;
begin
  select restaurant_id into v_resto from plats where id = p_plat_id;
  if v_resto is null or v_resto <> mon_restaurant() then
    raise exception 'Plat introuvable' using errcode='P0002';
  end if;
  if p_prix < 0 then raise exception 'Prix invalide' using errcode='22023'; end if;
  select coalesce(max(ordre), -1) + 1 into v_ordre from variantes_plat where plat_id = p_plat_id;
  insert into variantes_plat (plat_id, libelle_fr, prix, ordre)
  values (p_plat_id, coalesce(nullif(trim(p_libelle_fr),''), 'Standard'), p_prix, v_ordre)
  returning id into v_id;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'variante_creee',
          jsonb_build_object('plat_id', p_plat_id, 'libelle', p_libelle_fr, 'prix', p_prix), auth.uid());
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.editer_variante(p_variante_id uuid, p_libelle_fr text DEFAULT NULL::text, p_libelle_ar text DEFAULT NULL::text, p_libelle_en text DEFAULT NULL::text, p_prix numeric DEFAULT NULL::numeric, p_ordre integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid;
begin
  select p.restaurant_id into v_resto from variantes_plat v
    join plats p on p.id = v.plat_id where v.id = p_variante_id;
  if v_resto is null or v_resto <> mon_restaurant() then
    raise exception 'Variante introuvable' using errcode='P0002';
  end if;
  if p_prix is not null and p_prix < 0 then raise exception 'Prix invalide' using errcode='22023'; end if;
  update variantes_plat set
    libelle_fr = coalesce(p_libelle_fr, libelle_fr),
    libelle_ar = coalesce(p_libelle_ar, libelle_ar),
    libelle_en = coalesce(p_libelle_en, libelle_en),
    prix = coalesce(p_prix, prix),
    ordre = coalesce(p_ordre, ordre)
  where id = p_variante_id;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'variante_editee',
          jsonb_build_object('variante_id', p_variante_id, 'prix', p_prix), auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.supprimer_variante(p_variante_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid; v_plat uuid; v_reste int;
begin
  select p.restaurant_id, p.id into v_resto, v_plat
   from variantes_plat v join plats p on p.id = v.plat_id where v.id = p_variante_id;
  if v_resto is null or v_resto <> mon_restaurant() then
    raise exception 'Variante introuvable' using errcode='P0002';
  end if;
  select count(*) into v_reste from variantes_plat where plat_id = v_plat and id <> p_variante_id;
  if v_reste = 0 then raise exception 'Impossible de supprimer la dernière variante' using errcode='22023'; end if;
  if exists (select 1 from lignes_commande where variante_id = p_variante_id) then
    raise exception 'Variante utilisée dans une commande — impossible à supprimer' using errcode='23503';
  end if;
  delete from variantes_plat where id = p_variante_id;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'variante_supprimee', jsonb_build_object('variante_id', p_variante_id), auth.uid());
end $function$;

-- ---------------------------------------------------------------------------
-- Tables et planche de QR
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.creer_table()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid; v_id uuid; v_num int; v_token uuid;
begin
  v_resto := mon_restaurant();
  if v_resto is null then raise exception 'Interdit' using errcode='42501'; end if;
  select coalesce(max(numero), 0) + 1 into v_num from tables_resto where restaurant_id = v_resto;
  insert into tables_resto (restaurant_id, numero) values (v_resto, v_num)
    returning id, qr_token into v_id, v_token;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'table_creee', jsonb_build_object('numero', v_num, 'id', v_id), auth.uid());
  return jsonb_build_object('id', v_id, 'numero', v_num, 'qr_token', v_token);
end $function$;

CREATE OR REPLACE FUNCTION public.basculer_table(p_id uuid, p_active boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  update tables_resto set active = p_active
   where id = p_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Table introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), case when p_active then 'table_activee' else 'table_desactivee' end,
          jsonb_build_object('id', p_id), auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.regenerer_qr_table(p_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_token uuid;
begin
  update tables_resto set qr_token = gen_random_uuid()
   where id = p_id and restaurant_id = mon_restaurant()
   returning qr_token into v_token;
  if v_token is null then raise exception 'Table introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'qr_regenere', jsonb_build_object('id', p_id), auth.uid());
  return v_token;
end $function$;

-- ---------------------------------------------------------------------------
-- Zones de livraison
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.creer_zone(p_nom text, p_frais numeric, p_minimum numeric DEFAULT 0)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid; v_id uuid; v_ordre int;
begin
  v_resto := mon_restaurant();
  if v_resto is null then raise exception 'Interdit' using errcode='42501'; end if;
  if coalesce(trim(p_nom),'') = '' then raise exception 'Nom obligatoire' using errcode='22023'; end if;
  if p_frais < 0 or p_minimum < 0 then raise exception 'Valeurs invalides' using errcode='22023'; end if;
  select coalesce(max(ordre), 0) + 1 into v_ordre from zones_livraison where restaurant_id = v_resto;
  insert into zones_livraison (restaurant_id, nom, frais, minimum, ordre)
  values (v_resto, trim(p_nom), p_frais, p_minimum, v_ordre)
  returning id into v_id;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'zone_creee',
          jsonb_build_object('id', v_id, 'nom', p_nom, 'frais', p_frais, 'min', p_minimum), auth.uid());
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.editer_zone(p_id uuid, p_nom text DEFAULT NULL::text, p_frais numeric DEFAULT NULL::numeric, p_minimum numeric DEFAULT NULL::numeric, p_active boolean DEFAULT NULL::boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if p_frais is not null and p_frais < 0 then raise exception 'Frais invalides' using errcode='22023'; end if;
  if p_minimum is not null and p_minimum < 0 then raise exception 'Minimum invalide' using errcode='22023'; end if;
  update zones_livraison set
    nom = coalesce(nullif(trim(p_nom),''), nom),
    frais = coalesce(p_frais, frais),
    minimum = coalesce(p_minimum, minimum),
    active = coalesce(p_active, active)
  where id = p_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Zone introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'zone_editee', jsonb_build_object('id', p_id), auth.uid());
end $function$;

CREATE OR REPLACE FUNCTION public.supprimer_zone(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if exists (select 1 from sessions where zone_id = p_id) then
    raise exception 'Zone utilisée dans des commandes — désactivez-la plutôt' using errcode='23503';
  end if;
  delete from zones_livraison where id = p_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Zone introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'zone_supprimee', jsonb_build_object('id', p_id), auth.uid());
end $function$;

-- ---------------------------------------------------------------------------
-- Fiche restaurant
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.editer_restaurant(p_nom text DEFAULT NULL::text, p_slogan text DEFAULT NULL::text, p_adresse text DEFAULT NULL::text, p_telephone text DEFAULT NULL::text, p_horaires text DEFAULT NULL::text, p_facebook text DEFAULT NULL::text, p_instagram text DEFAULT NULL::text, p_delai_min_minutes integer DEFAULT NULL::integer, p_vitrine_active boolean DEFAULT NULL::boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_resto uuid;
begin
  v_resto := mon_restaurant();
  if v_resto is null then raise exception 'Interdit' using errcode='42501'; end if;
  if p_delai_min_minutes is not null and p_delai_min_minutes < 0 then
    raise exception 'Délai invalide' using errcode='22023';
  end if;
  update restaurants set
    nom = coalesce(nullif(trim(p_nom),''), nom),
    slogan = coalesce(p_slogan, slogan),
    adresse = coalesce(p_adresse, adresse),
    telephone = coalesce(p_telephone, telephone),
    horaires = coalesce(p_horaires, horaires),
    facebook = coalesce(p_facebook, facebook),
    instagram = coalesce(p_instagram, instagram),
    delai_min_minutes = coalesce(p_delai_min_minutes, delai_min_minutes),
    vitrine_active = coalesce(p_vitrine_active, vitrine_active)
  where id = v_resto;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'resto_edite',
          jsonb_build_object('champs_modifies',
            jsonb_build_object('nom', p_nom is not null, 'adresse', p_adresse is not null,
                               'telephone', p_telephone is not null, 'delai', p_delai_min_minutes is not null)),
          auth.uid());
end $function$;

-- ---------------------------------------------------------------------------
-- Lectures du gérant
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.historique_commandes(p_du date DEFAULT ((CURRENT_DATE - '7 days'::interval))::date, p_au date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(row_to_json(t) order by t.cree_le desc), '[]'::jsonb)
  from (
    select c.id, c.numero, c.statut, c.total, c.nom_convive, c.cree_le,
           c.motif_annulation, s.mode, s.client_telephone, s.client_adresse,
           tr.numero as table_numero
    from commandes c
    join sessions s on s.id = c.session_id
    left join tables_resto tr on tr.id = s.table_id
    where c.restaurant_id = mon_restaurant()
      and c.journee between p_du and p_au
    order by c.cree_le desc
    limit 500
  ) t;
$function$;

CREATE OR REPLACE FUNCTION public.journal_audit_gerant(p_limite integer DEFAULT 200)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(row_to_json(t) order by t.cree_le desc), '[]'::jsonb)
  from (
    select id, action, detail, acteur, cree_le
    from journal_audit
    where restaurant_id = mon_restaurant()
    order by cree_le desc
    limit least(coalesce(p_limite, 200), 500)
  ) t;
$function$;

-- ---------------------------------------------------------------------------
-- Droits — voir l'avertissement en tête de fichier
-- ---------------------------------------------------------------------------

-- Parcours anonymes : la vitrine et le scan d'un QR.
revoke execute on function public.vitrine(text)             from public;
revoke execute on function public.contexte_table(uuid)      from public;
grant  execute on function public.vitrine(text)             to anon, authenticated;
grant  execute on function public.contexte_table(uuid)      to anon, authenticated;

-- Panel gérant : authentifié seulement.
revoke execute on function public.creer_categorie(text, text, text)                                   from public, anon;
revoke execute on function public.editer_categorie(uuid, text, text, text, integer)                   from public, anon;
revoke execute on function public.supprimer_categorie(uuid)                                           from public, anon;
revoke execute on function public.creer_plat(uuid, text, numeric, text, boolean)                      from public, anon;
revoke execute on function public.editer_plat(uuid, text, text, text, text, text, text, boolean, integer) from public, anon;
revoke execute on function public.archiver_plat(uuid)                                                 from public, anon;
revoke execute on function public.restaurer_plat(uuid)                                                from public, anon;
revoke execute on function public.creer_variante(uuid, text, numeric)                                 from public, anon;
revoke execute on function public.editer_variante(uuid, text, text, text, numeric, integer)           from public, anon;
revoke execute on function public.supprimer_variante(uuid)                                            from public, anon;
revoke execute on function public.creer_table()                                                       from public, anon;
revoke execute on function public.basculer_table(uuid, boolean)                                       from public, anon;
revoke execute on function public.regenerer_qr_table(uuid)                                            from public, anon;
revoke execute on function public.creer_zone(text, numeric, numeric)                                  from public, anon;
revoke execute on function public.editer_zone(uuid, text, numeric, numeric, boolean)                  from public, anon;
revoke execute on function public.supprimer_zone(uuid)                                                from public, anon;
revoke execute on function public.editer_restaurant(text, text, text, text, text, text, text, integer, boolean) from public, anon;
revoke execute on function public.historique_commandes(date, date)                                    from public, anon;
revoke execute on function public.journal_audit_gerant(integer)                                       from public, anon;

grant execute on function public.creer_categorie(text, text, text)                                   to authenticated;
grant execute on function public.editer_categorie(uuid, text, text, text, integer)                   to authenticated;
grant execute on function public.supprimer_categorie(uuid)                                           to authenticated;
grant execute on function public.creer_plat(uuid, text, numeric, text, boolean)                      to authenticated;
grant execute on function public.editer_plat(uuid, text, text, text, text, text, text, boolean, integer) to authenticated;
grant execute on function public.archiver_plat(uuid)                                                 to authenticated;
grant execute on function public.restaurer_plat(uuid)                                                to authenticated;
grant execute on function public.creer_variante(uuid, text, numeric)                                 to authenticated;
grant execute on function public.editer_variante(uuid, text, text, text, numeric, integer)           to authenticated;
grant execute on function public.supprimer_variante(uuid)                                            to authenticated;
grant execute on function public.creer_table()                                                       to authenticated;
grant execute on function public.basculer_table(uuid, boolean)                                       to authenticated;
grant execute on function public.regenerer_qr_table(uuid)                                            to authenticated;
grant execute on function public.creer_zone(text, numeric, numeric)                                  to authenticated;
grant execute on function public.editer_zone(uuid, text, numeric, numeric, boolean)                  to authenticated;
grant execute on function public.supprimer_zone(uuid)                                                to authenticated;
grant execute on function public.editer_restaurant(text, text, text, text, text, text, text, integer, boolean) to authenticated;
grant execute on function public.historique_commandes(date, date)                                    to authenticated;
grant execute on function public.journal_audit_gerant(integer)                                       to authenticated;

commit;
