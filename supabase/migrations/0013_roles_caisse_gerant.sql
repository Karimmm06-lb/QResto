-- 0013 — Séparation des rôles caisse / gérant
--
-- Dépend de 0012, qui a rapatrié en migration les procédures du panel gérant
-- créées à la main dans Supabase. Ce fichier les redéfinit avec une garde de
-- rôle : les corps sont ceux de 0012, à la ligne `perform exiger_gerant()` près.
--
-- Problème corrigé
-- ----------------
-- Jusqu'ici un seul compte auth par restaurant ouvrait la caisse, l'admin et
-- la planche de QR. Toutes les procédures du panel gérant ne vérifiaient que
-- `mon_restaurant()` : le cloisonnement entre restaurants était bon, mais
-- n'importe quel utilisateur authentifié du restaurant pouvait changer les
-- prix, archiver des plats, régénérer les QR et lire le chiffre d'affaires.
-- Acceptable avec un pilote, intenable dès qu'un caissier salarié a le compte.
--
-- Principe
-- --------
-- Un claim `role` dans `app_metadata` : 'caisse' ou 'gerant'.
-- `mon_role()` retourne 'gerant' quand le claim est absent, pour que les
-- comptes existants continuent de fonctionner à l'identique après migration.
-- Aucune politique RLS n'est touchée : les deux rôles restent `authenticated`
-- côté Postgres, la distinction se fait dans les procédures SECURITY DEFINER.
--
-- Ce qui reste accessible à la caisse : réception des commandes, impression,
-- changement de statut, annulation, encaissement, clôture de journée, et la
-- bascule de disponibilité d'un plat (policy `caisse_bascule_dispo`, inchangée).
--
-- Après application
-- -----------------
--   1. Créer le compte caissier avec app_metadata = {"restaurant_id": "...", "role": "caisse"}
--   2. Ajouter {"role": "gerant"} à l'app_metadata du compte gérant existant
--   3. Les deux comptes doivent se reconnecter : le claim n'entre dans le JWT
--      qu'à l'émission d'un nouveau jeton.

begin;

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Même précaution que mon_restaurant() : app_metadata, jamais user_metadata,
-- cette dernière étant modifiable par l'utilisateur lui-même.
create or replace function mon_role()
returns text language sql stable security invoker set search_path = public as $$
  select coalesce(nullif(auth.jwt() -> 'app_metadata' ->> 'role', ''), 'gerant');
$$;

create or replace function exiger_gerant()
returns void language plpgsql stable security invoker set search_path = public as $$
begin
  if mon_role() <> 'gerant' then
    raise exception 'Action réservée au gérant' using errcode = '42501';
  end if;
end $$;

grant execute on function mon_role()      to authenticated;
grant execute on function exiger_gerant() to authenticated;

-- ---------------------------------------------------------------------------
-- Carte : catégories
-- ---------------------------------------------------------------------------

create or replace function public.creer_categorie(p_nom_fr text, p_nom_ar text default null::text, p_nom_en text default null::text)
returns uuid language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid; v_id uuid; v_ordre int;
begin
  perform exiger_gerant();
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

create or replace function public.editer_categorie(p_id uuid, p_nom_fr text default null::text, p_nom_ar text default null::text, p_nom_en text default null::text, p_ordre integer default null::integer)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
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

create or replace function public.supprimer_categorie(p_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare v_reste int;
begin
  perform exiger_gerant();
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

create or replace function public.creer_plat(p_categorie_id uuid, p_nom_fr text, p_prix numeric, p_desc_fr text default null::text, p_livrable boolean default true)
returns uuid language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid; v_plat uuid; v_ordre int;
begin
  perform exiger_gerant();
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

create or replace function public.editer_plat(p_plat_id uuid, p_nom_fr text default null::text, p_nom_ar text default null::text, p_nom_en text default null::text, p_desc_fr text default null::text, p_desc_ar text default null::text, p_desc_en text default null::text, p_livrable boolean default null::boolean, p_ordre integer default null::integer)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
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

create or replace function public.archiver_plat(p_plat_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
  update plats set archive = true
   where id = p_plat_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Plat introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'plat_archive', jsonb_build_object('plat_id', p_plat_id), auth.uid());
end $function$;

create or replace function public.restaurer_plat(p_plat_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
  update plats set archive = false
   where id = p_plat_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Plat introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), 'plat_restaure', jsonb_build_object('plat_id', p_plat_id), auth.uid());
end $function$;

-- ---------------------------------------------------------------------------
-- Carte : variantes — c'est ici que vivent les prix
-- ---------------------------------------------------------------------------

create or replace function public.creer_variante(p_plat_id uuid, p_libelle_fr text, p_prix numeric)
returns uuid language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid; v_id uuid; v_ordre int;
begin
  perform exiger_gerant();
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

create or replace function public.editer_variante(p_variante_id uuid, p_libelle_fr text default null::text, p_libelle_ar text default null::text, p_libelle_en text default null::text, p_prix numeric default null::numeric, p_ordre integer default null::integer)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid;
begin
  perform exiger_gerant();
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

create or replace function public.supprimer_variante(p_variante_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid; v_plat uuid; v_reste int;
begin
  perform exiger_gerant();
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
-- Tables et QR
-- ---------------------------------------------------------------------------

create or replace function public.creer_table()
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid; v_id uuid; v_num int; v_token uuid;
begin
  perform exiger_gerant();
  v_resto := mon_restaurant();
  if v_resto is null then raise exception 'Interdit' using errcode='42501'; end if;
  select coalesce(max(numero), 0) + 1 into v_num from tables_resto where restaurant_id = v_resto;
  insert into tables_resto (restaurant_id, numero) values (v_resto, v_num)
    returning id, qr_token into v_id, v_token;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (v_resto, 'table_creee', jsonb_build_object('numero', v_num, 'id', v_id), auth.uid());
  return jsonb_build_object('id', v_id, 'numero', v_num, 'qr_token', v_token);
end $function$;

create or replace function public.basculer_table(p_id uuid, p_active boolean)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
  update tables_resto set active = p_active
   where id = p_id and restaurant_id = mon_restaurant();
  if not found then raise exception 'Table introuvable' using errcode='P0002'; end if;
  insert into journal_audit (restaurant_id, action, detail, acteur)
  values (mon_restaurant(), case when p_active then 'table_activee' else 'table_desactivee' end,
          jsonb_build_object('id', p_id), auth.uid());
end $function$;

create or replace function public.regenerer_qr_table(p_id uuid)
returns uuid language plpgsql security definer set search_path to 'public' as $function$
declare v_token uuid;
begin
  perform exiger_gerant();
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

create or replace function public.creer_zone(p_nom text, p_frais numeric, p_minimum numeric default 0)
returns uuid language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid; v_id uuid; v_ordre int;
begin
  perform exiger_gerant();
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

create or replace function public.editer_zone(p_id uuid, p_nom text default null::text, p_frais numeric default null::numeric, p_minimum numeric default null::numeric, p_active boolean default null::boolean)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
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

create or replace function public.supprimer_zone(p_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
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

create or replace function public.editer_restaurant(p_nom text default null::text, p_slogan text default null::text, p_adresse text default null::text, p_telephone text default null::text, p_horaires text default null::text, p_facebook text default null::text, p_instagram text default null::text, p_delai_min_minutes integer default null::integer, p_vitrine_active boolean default null::boolean)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare v_resto uuid;
begin
  perform exiger_gerant();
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
-- Lecture du chiffre d'affaires et du journal
-- Passées de `language sql` à plpgsql pour pouvoir porter la garde.
-- ---------------------------------------------------------------------------

create or replace function public.historique_commandes(p_du date default ((current_date - '7 days'::interval))::date, p_au date default current_date)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
  return (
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
    ) t);
end $function$;

create or replace function public.journal_audit_gerant(p_limite integer default 200)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $function$
begin
  perform exiger_gerant();
  return (
    select coalesce(jsonb_agg(row_to_json(t) order by t.cree_le desc), '[]'::jsonb)
    from (
      select id, action, detail, acteur, cree_le
      from journal_audit
      where restaurant_id = mon_restaurant()
      order by cree_le desc
      limit least(coalesce(p_limite, 200), 500)
    ) t);
end $function$;

-- ---------------------------------------------------------------------------
-- Le journal d'audit reste lisible en direct par la caisse via la policy
-- `caisse_lit_audit`. Si le gérant ne veut pas que sa caisse voie l'historique
-- des changements de prix, restreindre cette policy est une décision à part :
-- elle alimente l'écran d'audit de caisse aujourd'hui.
-- ---------------------------------------------------------------------------

commit;
