-- Buscarrete: schema completo para Supabase
-- Pégalo entero en el SQL Editor de tu proyecto (Database > SQL Editor) y ejecútalo una vez.
-- Incluye: tablas, triggers, RLS, bucket de flyers y 30 eventos de ejemplo con fechas relativas a hoy.


create extension if not exists unaccent with schema extensions;

-- ---------- Tipos ----------
create type public.user_role as enum ('admin', 'usuario');
create type public.event_status as enum ('draft', 'published');

-- ---------- Perfiles ----------
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  display_name text,
  role public.user_role not null default 'usuario',
  created_at timestamptz not null default now()
);

-- Crea el perfil automáticamente al registrarse
create function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name', new.email));
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Helper para RLS (security definer evita recursión sobre profiles)
create function public.is_admin()
returns boolean
language sql
stable
security definer set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

-- ---------- Eventos ----------
create table public.events (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  description text,
  starts_at timestamptz not null,
  ends_at timestamptz,
  comuna text not null,
  address text,
  lat double precision,
  lng double precision,
  price_min integer check (price_min >= 0),
  price_max integer check (price_max >= price_min),
  genres text[] not null default '{}',
  min_age smallint,
  tickets_url text,
  image_url text,
  status public.event_status not null default 'draft',
  source text not null default 'admin',          -- seed | scraper:<sitio> | admin
  source_url text unique,
  source_raw text,
  dedupe_key text,                                -- titulo normalizado + fecha + comuna
  search_vector tsvector,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ends_at is null or ends_at >= starts_at)
);

create index events_starts_at_idx on public.events (starts_at);
create index events_comuna_idx on public.events (comuna);
create index events_status_starts_idx on public.events (status, starts_at);
create index events_genres_idx on public.events using gin (genres);
create index events_search_idx on public.events using gin (search_vector);
create unique index events_dedupe_key_idx on public.events (dedupe_key) where dedupe_key is not null;

-- search_vector + dedupe_key + updated_at se calculan en un trigger
-- (unaccent no es immutable, así que no sirve en una columna generada)
create function public.events_before_write()
returns trigger
language plpgsql
set search_path = public, extensions
as $$
begin
  new.search_vector :=
    setweight(to_tsvector('spanish', unaccent(coalesce(new.title, ''))), 'A') ||
    setweight(to_tsvector('spanish', unaccent(coalesce(new.comuna, '') || ' ' || array_to_string(new.genres, ' '))), 'B') ||
    setweight(to_tsvector('spanish', unaccent(coalesce(new.description, ''))), 'C');
  new.dedupe_key :=
    lower(regexp_replace(unaccent(new.title), '[^a-zA-Z0-9]+', '', 'g'))
    || '|' || to_char(new.starts_at at time zone 'America/Santiago', 'YYYY-MM-DD')
    || '|' || lower(unaccent(new.comuna));
  new.updated_at := now();
  return new;
end;
$$;

create trigger events_before_write
  before insert or update on public.events
  for each row execute function public.events_before_write();

-- ---------- Favoritos ----------
create table public.favorites (
  user_id uuid not null references auth.users (id) on delete cascade,
  event_id uuid not null references public.events (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, event_id)
);

-- ---------- Corridas del scraper ----------
create table public.scrape_runs (
  id bigint generated always as identity primary key,
  source text not null,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  found integer not null default 0,
  inserted integer not null default 0,
  updated integer not null default 0,
  errors integer not null default 0,
  error_log jsonb not null default '[]'
);

-- ---------- RLS ----------
alter table public.profiles enable row level security;
alter table public.events enable row level security;
alter table public.favorites enable row level security;
alter table public.scrape_runs enable row level security;

-- profiles: cada uno ve el suyo; admin ve todos. Nadie se cambia el rol desde el cliente.
create policy "profiles_select_own_or_admin" on public.profiles
  for select using (id = auth.uid() or public.is_admin());
create policy "profiles_update_own" on public.profiles
  for update using (id = auth.uid()) with check (id = auth.uid());
-- el cliente solo puede editar display_name (el rol se cambia con service_role)
revoke update on public.profiles from anon, authenticated;
grant update (display_name) on public.profiles to authenticated;

-- events: público lee solo publicados (los pasados se filtran en la consulta); admin todo
create policy "events_public_read" on public.events
  for select using (status = 'published' or public.is_admin());
create policy "events_admin_insert" on public.events
  for insert with check (public.is_admin());
create policy "events_admin_update" on public.events
  for update using (public.is_admin()) with check (public.is_admin());
create policy "events_admin_delete" on public.events
  for delete using (public.is_admin());

-- favorites: solo los propios
create policy "favorites_own_select" on public.favorites
  for select using (user_id = auth.uid());
create policy "favorites_own_insert" on public.favorites
  for insert with check (user_id = auth.uid());
create policy "favorites_own_delete" on public.favorites
  for delete using (user_id = auth.uid());

-- scrape_runs: solo admin lee; escribe el script con service_role (salta RLS)
create policy "scrape_runs_admin_read" on public.scrape_runs
  for select using (public.is_admin());

-- ---------- Storage: bucket de flyers ----------
insert into storage.buckets (id, name, public)
values ('flyers', 'flyers', true)
on conflict (id) do nothing;

create policy "flyers_public_read" on storage.objects
  for select using (bucket_id = 'flyers');
create policy "flyers_admin_write" on storage.objects
  for insert with check (bucket_id = 'flyers' and public.is_admin());
create policy "flyers_admin_delete" on storage.objects
  for delete using (bucket_id = 'flyers' and public.is_admin());

-- ---------- Seed: 30 eventos de ejemplo (fechas siempre próximas) ----------
insert into public.events
  (title, description, starts_at, ends_at, comuna, address, lat, lng, price_min, price_max, genres, min_age, status, source, source_url)
values
  ('Perreo Hasta Abajo', 'Noche de reggaetón old school y nuevo, con DJ residente y happy hour hasta la 1.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:30') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:30') at time zone 'America/Santiago' + interval '5 hours', 'Ñuñoa', 'Av. Irarrázaval 3400', -33.46290, -70.60350, 8000, 12000, '{reggaeton,urbano}', 18, 'published', 'seed', 'seed://1'),
  ('Techno Bunker', 'Line-up de techno industrial en galpón, sonido Funktion-One y visuales.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:59') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:59') at time zone 'America/Santiago' + interval '5 hours', 'Santiago', 'San Diego 1100', -33.45010, -70.66450, 15000, 22000, '{techno,electronica}', 18, 'published', 'seed', 'seed://2'),
  ('Cumbia en el Patio', 'Cumbia chilena y sonidera en vivo con tres bandas. Patio techado.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago' + interval '5 hours', 'Recoleta', 'Pío Nono 200', -33.40440, -70.63760, 5000, 7000, '{cumbia}', 18, 'published', 'seed', 'seed://3'),
  ('After Office Terraza', 'After office con vista a la cordillera, house suave y 2x1 en schops hasta las 21.', (((now() at time zone 'America/Santiago')::date + 0) + time '19:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + 0) + time '19:00') at time zone 'America/Santiago' + interval '5 hours', 'Providencia', 'Av. Providencia 2100', -33.43620, -70.60930, 0, 0, '{house,pop}', 18, 'published', 'seed', 'seed://4'),
  ('Noche de Salsa Dura', 'Clase abierta de salsa a las 21 y luego baile social con orquesta.', (((now() at time zone 'America/Santiago')::date + ((4 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((4 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:00') at time zone 'America/Santiago' + interval '5 hours', 'Santiago', 'Merced 500', -33.44890, -70.67170, 4000, 6000, '{salsa,latino}', 18, 'published', 'seed', 'seed://5'),
  ('Bachata Social Ñuñoa', 'Social de bachata sensual y dominicana. Clase de nivel inicial incluida.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:30') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:30') at time zone 'America/Santiago' + interval '5 hours', 'Ñuñoa', 'Plaza Ñuñoa', -33.45210, -70.60230, 5000, 5000, '{bachata,latino}', 18, 'published', 'seed', 'seed://6'),
  ('Tocata Indie Bellavista', 'Tres bandas emergentes de indie y post-punk local.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:00') at time zone 'America/Santiago' + interval '5 hours', 'Providencia', 'Constitución 40', -33.43500, -70.60330, 6000, 8000, '{indie,rock}', 18, 'published', 'seed', 'seed://7'),
  ('Trap & Drill Night', 'Lo más sonado del trap chileno y argentino, con show en vivo de artista invitado.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago' + interval '5 hours', 'San Miguel', 'Gran Avenida 5000', -33.49580, -70.64740, 10000, 15000, '{trap,urbano}', 18, 'published', 'seed', 'seed://8'),
  ('Jazz en el Sótano', 'Trío de jazz en vivo, cócteles de autor y ambiente íntimo.', (((now() at time zone 'America/Santiago')::date + ((3 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((3 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '21:00') at time zone 'America/Santiago' + interval '5 hours', 'Providencia', 'Antonio Bellet 120', -33.42540, -70.60810, 7000, 7000, '{jazz}', 18, 'published', 'seed', 'seed://9'),
  ('Fiesta Ochentera', 'Hits de los 80 y 90, concurso de disfraces con premios.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago' + interval '5 hours', 'Las Condes', 'Av. El Bosque Norte 500', -33.41130, -70.56820, 12000, 15000, '{pop,retro}', 21, 'published', 'seed', 'seed://10'),
  ('Rooftop House Sessions', 'House y deep house al atardecer en rooftop. Cupos limitados.', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '17:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '17:00') at time zone 'America/Santiago' + interval '5 hours', 'Vitacura', 'Av. Nueva Costanera 3800', -33.38760, -70.57560, 18000, 25000, '{house,electronica}', 21, 'published', 'seed', 'seed://11'),
  ('Karaoke Sin Vergüenza', 'Karaoke abierto toda la noche, sin cover.', (((now() at time zone 'America/Santiago')::date + 0) + time '21:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + 0) + time '21:00') at time zone 'America/Santiago' + interval '5 hours', 'Ñuñoa', 'Av. Grecia 2000', -33.46290, -70.60350, 0, 0, '{pop}', 18, 'published', 'seed', 'seed://12'),
  ('Rock Nacional en Vivo', 'Tributos a Los Prisioneros y Los Tres.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago' + interval '5 hours', 'La Florida', 'Av. Vicuña Mackenna 7100', -33.52320, -70.59320, 8000, 10000, '{rock}', 18, 'published', 'seed', 'seed://13'),
  ('Reggaetón Clásico Maipú', 'Puro reggaetón 2005-2015, barra abierta hasta la 1 con entrada VIP.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago' + interval '5 hours', 'Maipú', 'Av. Pajaritos 2000', -33.50740, -70.75560, 6000, 15000, '{reggaeton}', 18, 'published', 'seed', 'seed://14'),
  ('Electrónica en la Fábrica', 'Fiesta de electrónica progresiva en antigua fábrica textil.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago' + interval '5 hours', 'Quinta Normal', 'Av. Matucana 800', -33.43280, -70.69700, 12000, 18000, '{electronica,techno}', 18, 'published', 'seed', 'seed://15'),
  ('Cumbia Villera y Más', 'Cumbia argentina, villera y chilena hasta que salga el sol.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:30') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:30') at time zone 'America/Santiago' + interval '5 hours', 'Estación Central', 'Av. Libertador Bernardo O''Higgins 3300', -33.45900, -70.70040, 5000, 5000, '{cumbia}', 18, 'published', 'seed', 'seed://16'),
  ('Noche Latina Las Condes', 'Salsa, merengue, bachata y reggaetón. Clase de salsa gratis a las 22.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago' + interval '5 hours', 'Las Condes', 'Av. Apoquindo 4500', -33.40410, -70.57180, 10000, 10000, '{latino,salsa,bachata}', 21, 'published', 'seed', 'seed://17'),
  ('Indie Pop Party', 'Indie pop, britpop y alternativo de los 2000.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago' + interval '5 hours', 'Santiago', 'Lastarria 90', -33.45250, -70.66330, 7000, 9000, '{indie,pop}', 18, 'published', 'seed', 'seed://18'),
  ('Open Mic Comedia + Fiesta', 'Stand-up abierto y después fiesta con DJ de pop latino.', (((now() at time zone 'America/Santiago')::date + ((4 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:30') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((4 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:30') at time zone 'America/Santiago' + interval '5 hours', 'Providencia', 'Av. Manuel Montt 400', -33.43020, -70.60570, 3000, 3000, '{pop,latino}', 18, 'published', 'seed', 'seed://19'),
  ('Techno al Aire Libre', 'Fiesta diurna de techno melódico en parque privado.', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '14:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '14:00') at time zone 'America/Santiago' + interval '5 hours', 'Lo Barnechea', 'Camino Farellones 1500', -33.34700, -70.51680, 20000, 30000, '{techno,electronica}', 18, 'published', 'seed', 'seed://20'),
  ('Fiesta Universitaria Macul', 'Mechona extendida: reggaetón, cumbia y pop. Descuento con TNE.', (((now() at time zone 'America/Santiago')::date + ((4 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((4 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '22:00') at time zone 'America/Santiago' + interval '5 hours', 'Macul', 'Av. Macul 3000', -33.49440, -70.59920, 3000, 5000, '{reggaeton,cumbia,pop}', 18, 'published', 'seed', 'seed://21'),
  ('Hip Hop Underground', 'Batallas de freestyle y DJ set de boom bap.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:00') at time zone 'America/Santiago' + interval '5 hours', 'Independencia', 'Av. Independencia 1000', -33.41460, -70.66860, 4000, 4000, '{hiphop,urbano}', 18, 'published', 'seed', 'seed://22'),
  ('Noche de Boleros y Vino', 'Boleros en vivo con degustación de vinos del Maipo.', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:30') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((5 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:30') at time zone 'America/Santiago' + interval '5 hours', 'La Reina', 'Av. Larraín 6000', -33.45100, -70.54600, 15000, 15000, '{bolero}', 18, 'published', 'seed', 'seed://23'),
  ('Metal en el Galpón', 'Cuatro bandas de metal nacional. Mosh pit garantizado.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '19:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '19:00') at time zone 'America/Santiago' + interval '5 hours', 'San Joaquín', 'Av. Santa Rosa 2500', -33.49720, -70.62320, 7000, 10000, '{metal,rock}', 18, 'published', 'seed', 'seed://24'),
  ('Pool Party Electrónica', 'Fiesta en piscina con DJs de house y tech house. Lleva traje de baño.', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '13:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '13:00') at time zone 'America/Santiago' + interval '5 hours', 'Peñalolén', 'Av. Grecia 8000', -33.48140, -70.53760, 15000, 20000, '{house,electronica}', 18, 'published', 'seed', 'seed://25'),
  ('Cumbia Sur Puente Alto', 'Cumbia sureña y ranchera en vivo, ambiente familiar hasta las 22.', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '16:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((0 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '16:00') at time zone 'America/Santiago' + interval '5 hours', 'Puente Alto', 'Av. Concha y Toro 1500', -33.61580, -70.57600, 0, 0, '{cumbia,ranchera}', null, 'published', 'seed', 'seed://26'),
  ('K-Pop Dance Night', 'Random play dance y fiesta K-pop toda la noche.', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((6 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '20:00') at time zone 'America/Santiago' + interval '5 hours', 'Santiago', 'Av. Portugal 300', -33.44890, -70.67170, 6000, 6000, '{kpop,pop}', 15, 'published', 'seed', 'seed://27'),
  ('Reggaetón Rooftop Providencia', 'Reggaetón y urbano latino en terraza con vista.', (((now() at time zone 'America/Santiago')::date + 3) + time '22:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + 3) + time '22:00') at time zone 'America/Santiago' + interval '5 hours', 'Providencia', 'Av. Nueva Providencia 1900', -33.42660, -70.61410, 10000, 14000, '{reggaeton,urbano}', 21, 'published', 'seed', 'seed://28'),
  ('Techno Miércoles', 'Techno a mitad de semana, cover liberado antes de las 0.', (((now() at time zone 'America/Santiago')::date + ((3 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + ((3 - extract(dow from (now() at time zone 'America/Santiago')::date)::int + 7) % 7)) + time '23:00') at time zone 'America/Santiago' + interval '5 hours', 'Santiago', 'Bombero Núñez 100', -33.45250, -70.66330, 0, 5000, '{techno}', 18, 'published', 'seed', 'seed://29'),
  ('Fiesta de Fin de Año Adelantada', 'Cotillón, espumante y los éxitos del año en pop y reggaetón.', (((now() at time zone 'America/Santiago')::date + 9) + time '22:30') at time zone 'America/Santiago', (((now() at time zone 'America/Santiago')::date + 9) + time '22:30') at time zone 'America/Santiago' + interval '5 hours', 'Ñuñoa', 'Av. José Pedro Alessandri 1200', -33.45570, -70.59390, 15000, 20000, '{pop,reggaeton}', 18, 'published', 'seed', 'seed://30')
on conflict (source_url) do nothing;

-- Para hacerte admin (después de iniciar sesión una vez en la app):
-- update public.profiles set role = 'admin' where id = (select id from auth.users where email = 'TU-EMAIL');
