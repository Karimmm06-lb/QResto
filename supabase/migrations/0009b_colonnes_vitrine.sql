-- 0009b — Colonnes de la vitrine et du filtrage livraison
--
-- Pourquoi ce numéro intercalaire. Ces neuf colonnes avaient été ajoutées à la
-- main dans l'éditeur Supabase et ne figuraient dans aucune migration : la base
-- ne se reconstruisait donc plus depuis zéro. La migration 0010
-- (vitrine_par_jeton) lit r.slogan, r.telephone, r.adresse… ; elle échoue tant
-- que ces colonnes n'existent pas. Il fallait donc les créer AVANT 0010, d'où
-- ce 0009b plutôt qu'un 0014 placé en fin de chaîne.
--
-- Définitions relevées en production (information_schema.columns,
-- pg_constraint) le 2026-12-07, et reproduites à l'identique : types, nullité,
-- valeurs par défaut, contrainte d'unicité sur le slug.
--
-- Chaque ordre est idempotent : rejouée sur la production, cette migration ne
-- change rien.

-- Vitrine publique du restaurant : coordonnées et réseaux sociaux affichés sur
-- resto.html, et interrupteur d'ouverture de la vitrine.
alter table restaurants add column if not exists slogan         text;
alter table restaurants add column if not exists adresse        text;
alter table restaurants add column if not exists telephone      text;
alter table restaurants add column if not exists horaires       text;
alter table restaurants add column if not exists instagram      text;
alter table restaurants add column if not exists facebook       text;

-- Identifiant lisible du restaurant dans l'URL de la vitrine. Unique, et
-- nullable : un restaurant peut exister avant qu'on lui attribue un slug.
alter table restaurants add column if not exists slug           text;

do $$
begin
  alter table restaurants add constraint restaurants_slug_key unique (slug);
exception
  when duplicate_table then null;   -- l'index existe déjà
  when duplicate_object then null;  -- la contrainte existe déjà
end $$;

-- Faux par défaut : une vitrine ne s'ouvre qu'une fois le contenu renseigné.
alter table restaurants
  add column if not exists vitrine_active boolean not null default false;

-- Un plat n'est pas forcément livrable (plats fragiles, à consommer chaud).
-- Vrai par défaut : la migration 0011 s'appuie sur cette colonne pour écarter
-- les non-livrables des commandes en livraison.
alter table plats
  add column if not exists livrable boolean not null default true;
