-- Buscarrete: schema completo para Supabase
-- Pégalo entero en el SQL Editor de tu proyecto y ejecútalo una vez.
-- Requisito: Authentication → Sign In / Providers → activar "Allow anonymous sign-ins".
-- Crea tablas, reglas (triggers), RLS real con Anonymous Auth, Realtime y datos de ejemplo.

-- Para correrlo de nuevo desde cero, descomenta:
-- drop table if exists public.activity, public.tag_votes, public.profile_tags, public.tags, public.plan_links, public.plan_members, public.plans, public.contacts, public.profiles cascade;

-- ---------- Perfiles ----------
-- Cada visitante entra con signInAnonymously(): su id es auth.uid().
-- (Sin FK a auth.users para que existan los perfiles de ejemplo.)
create table public.profiles (
  id uuid primary key default auth.uid(),
  handle text unique not null check (handle ~ '^[a-z0-9_.]{2,20}$'),
  created_at timestamptz not null default now()
);

-- Contacto privado: solo lo ve su dueño y quien hizo match con él
create table public.contacts (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  contacto text check (char_length(contacto) <= 60)
);

-- ---------- Planes ----------
create table public.plans (
  id uuid primary key default gen_random_uuid(),
  titulo text not null check (char_length(titulo) between 3 and 60),
  descripcion text check (char_length(descripcion) <= 400),
  cuando text not null check (char_length(cuando) <= 40),
  lugar text not null check (char_length(lugar) <= 40),
  tipo text not null check (tipo in ('grupal', 'dos')),
  categoria text not null default 'plan'
    check (categoria in ('plan', 'concierto', 'festival', 'hackaton', 'anime', 'partido', 'standup')),
  min_personas smallint not null default 4 check (min_personas between 2 and 50),
  fondo text not null default 'linear-gradient(135deg, #ff2d95, #7b2dff)',
  creador_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  motivados int not null default 0,                -- conteos públicos, los mantiene un trigger
  postulantes int not null default 0,
  desbloqueado_at timestamptz,
  created_at timestamptz not null default now(),
  check (tipo = 'grupal' or min_personas = 2)
);

-- Link del grupo: solo lo ven los motivados de un plan desbloqueado (y quien lo creó)
create table public.plan_links (
  plan_id uuid primary key references public.plans (id) on delete cascade,
  whatsapp_link text not null check (whatsapp_link ~ '^https://')
);

-- motivado: se sumó a un plan grupal (o creó el plan)
-- postulante: se postuló a un plan de a dos · elegido: el postulante elegido
create table public.plan_members (
  plan_id uuid not null references public.plans (id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  estado text not null check (estado in ('motivado', 'postulante', 'elegido')),
  created_at timestamptz not null default now(),
  primary key (plan_id, user_id)
);
create index plan_members_user_idx on public.plan_members (user_id);

-- ---------- Etiquetas ----------
create table public.tags (slug text primary key, nombre text not null);
create table public.profile_tags (
  user_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  tag text not null references public.tags (slug),
  primary key (user_id, tag)
);
-- Solo suman, nunca restan
create table public.tag_votes (
  target_id uuid not null,
  tag text not null,
  voter_id uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (target_id, tag, voter_id),
  foreign key (target_id, tag) references public.profile_tags (user_id, tag) on delete cascade,
  check (voter_id <> target_id)
);

-- ---------- Actividad (feed en vivo del proyector) ----------
create table public.activity (
  id bigint generated always as identity primary key,
  tipo text not null,                              -- plan_nuevo | sumado | desbloqueo | match | nivel
  texto text not null,
  created_at timestamptz not null default now()
);

-- ---------- Funciones auxiliares (security definer: evitan recursión en RLS) ----------
create function public.handle_of(uid uuid) returns text
language sql stable security definer set search_path = public
as $$ select '@' || handle from public.profiles where id = uid $$;

create function public.is_plan_creator(pid uuid) returns boolean
language sql stable security definer set search_path = public
as $$ select exists (select 1 from public.plans where id = pid and creador_id = auth.uid()) $$;

-- ¿auth.uid() está "dentro" (motivado o elegido) de un plan desbloqueado?
create function public.is_inside_unlocked(pid uuid) returns boolean
language sql stable security definer set search_path = public
as $$ select exists (
  select 1 from public.plan_members m join public.plans p on p.id = m.plan_id
  where m.plan_id = pid and m.user_id = auth.uid() and m.estado in ('motivado', 'elegido') and p.desbloqueado_at is not null) $$;

-- ¿a y b compartieron un plan desbloqueado? (requisito para votar etiquetas)
create function public.shared_unlocked(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public
as $$ select exists (
  select 1 from public.plans p
  join public.plan_members ma on ma.plan_id = p.id and ma.user_id = a and ma.estado in ('motivado', 'elegido')
  join public.plan_members mb on mb.plan_id = p.id and mb.user_id = b and mb.estado in ('motivado', 'elegido')
  where p.desbloqueado_at is not null) $$;

-- ¿auth.uid() hizo match con otro en un plan de a dos?
create function public.matched_with(other uuid) returns boolean
language sql stable security definer set search_path = public
as $$ select exists (
  select 1 from public.plans p join public.plan_members m on m.plan_id = p.id and m.estado = 'elegido'
  where p.tipo = 'dos' and ((p.creador_id = auth.uid() and m.user_id = other) or (p.creador_id = other and m.user_id = auth.uid()))) $$;

-- ---------- Reglas (triggers) ----------
create function public.on_plan_created() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  insert into public.plan_members (plan_id, user_id, estado) values (new.id, new.creador_id, 'motivado');
  insert into public.activity (tipo, texto)
  values ('plan_nuevo', public.handle_of(new.creador_id) || ' creó «' || new.titulo || '»');
  return new;
end $$;
create trigger plan_created after insert on public.plans
  for each row execute function public.on_plan_created();

-- Mantiene los conteos, publica actividad y desbloquea
create function public.on_member_change() returns trigger
language plpgsql security definer set search_path = public
as $$
declare p public.plans; pid uuid := coalesce(new.plan_id, old.plan_id);
begin
  update public.plans set
    motivados = (select count(*) from public.plan_members where plan_id = pid and estado = 'motivado'),
    postulantes = (select count(*) from public.plan_members where plan_id = pid and estado <> 'motivado')
  where id = pid returning * into p;
  if tg_op = 'DELETE' then return old; end if;
  if tg_op = 'INSERT' and new.user_id <> p.creador_id then
    insert into public.activity (tipo, texto) values ('sumado',
      case when new.estado = 'postulante' then 'Alguien se postuló a «' || p.titulo || '»'
           else 'Se sumó un motivado a «' || p.titulo || '»' end);
  end if;
  if p.desbloqueado_at is null then
    if p.tipo = 'grupal' and p.motivados >= p.min_personas then
      update public.plans set desbloqueado_at = now() where id = p.id;
      insert into public.activity (tipo, texto) values ('desbloqueo', 'Se desbloqueó «' || p.titulo || '»');
    elsif p.tipo = 'dos' and new.estado = 'elegido' then
      update public.plans set desbloqueado_at = now() where id = p.id;
      insert into public.activity (tipo, texto) values ('match', 'Hubo match en «' || p.titulo || '»');
    end if;
  end if;
  return new;
end $$;
create trigger member_change after insert or update or delete on public.plan_members
  for each row execute function public.on_member_change();

-- De a dos: solo se elige a un postulante, y uno por plan
create function public.before_member_update() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if new.plan_id <> old.plan_id or new.user_id <> old.user_id then raise exception 'No se puede mover un miembro'; end if;
  if new.estado = 'elegido' and old.estado <> 'postulante' then raise exception 'Solo se puede elegir a un postulante'; end if;
  if new.estado = 'elegido' and exists (select 1 from public.plan_members where plan_id = new.plan_id and estado = 'elegido') then
    raise exception 'Este plan ya tiene compañía elegida';
  end if;
  return new;
end $$;
create trigger member_before_update before update on public.plan_members
  for each row execute function public.before_member_update();

-- Los conteos y el desbloqueo solo los cambian los triggers
create function public.protect_plan_fields() returns trigger
language plpgsql set search_path = public
as $$
begin
  if current_setting('role', true) in ('anon', 'authenticated') and pg_trigger_depth() = 1 then
    new.motivados := old.motivados; new.postulantes := old.postulantes;
    new.desbloqueado_at := old.desbloqueado_at; new.creador_id := old.creador_id;
  end if;
  return new;
end $$;
create trigger plans_protect before update on public.plans
  for each row execute function public.protect_plan_fields();

-- Niveles: 3, 8 y 16 votos en una etiqueta
create function public.on_tag_vote() returns trigger
language plpgsql security definer set search_path = public
as $$
declare n int; lvl int; nombre text;
begin
  select count(*) into n from public.tag_votes where target_id = new.target_id and tag = new.tag;
  lvl := case n when 3 then 1 when 8 then 2 when 16 then 3 end;
  if lvl is not null then
    select t.nombre into nombre from public.tags t where t.slug = new.tag;
    insert into public.activity (tipo, texto)
    values ('nivel', public.handle_of(new.target_id) || ' subió «' || nombre || '» a Nv.' || lvl);
  end if;
  return new;
end $$;
create trigger tag_vote after insert on public.tag_votes
  for each row execute function public.on_tag_vote();

-- ---------- RLS ----------
alter table public.profiles enable row level security;
alter table public.contacts enable row level security;
alter table public.plans enable row level security;
alter table public.plan_links enable row level security;
alter table public.plan_members enable row level security;
alter table public.tags enable row level security;
alter table public.profile_tags enable row level security;
alter table public.tag_votes enable row level security;
alter table public.activity enable row level security;

-- Lectura pública: apodos, planes (con conteos), etiquetas, votos y feed
create policy "read" on public.profiles for select using (true);
create policy "read" on public.plans for select using (true);
create policy "read" on public.tags for select using (true);
create policy "read" on public.profile_tags for select using (true);
create policy "read" on public.tag_votes for select using (true);
create policy "read" on public.activity for select using (true);

-- Perfil y contacto: cada uno el suyo
create policy "own_insert" on public.profiles for insert to authenticated with check (id = auth.uid());
create policy "own_update" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
create policy "own_or_match" on public.contacts for select to authenticated using (user_id = auth.uid() or public.matched_with(user_id));
create policy "own_insert" on public.contacts for insert to authenticated with check (user_id = auth.uid());
create policy "own_update" on public.contacts for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Planes: crear a tu nombre; editar o borrar solo los tuyos
create policy "own_insert" on public.plans for insert to authenticated with check (creador_id = auth.uid());
create policy "own_update" on public.plans for update to authenticated using (creador_id = auth.uid());
create policy "own_delete" on public.plans for delete to authenticated using (creador_id = auth.uid());

-- Link de WhatsApp: quien creó el plan, o los de adentro una vez desbloqueado
create policy "creator_or_inside" on public.plan_links for select to authenticated
  using (public.is_plan_creator(plan_id) or public.is_inside_unlocked(plan_id));
create policy "creator_insert" on public.plan_links for insert to authenticated with check (public.is_plan_creator(plan_id));
create policy "creator_update" on public.plan_links for update to authenticated using (public.is_plan_creator(plan_id));

-- Miembros: nadie ve quién se anotó hasta desbloquear (sin quedar como el único)
create policy "own_creator_or_inside" on public.plan_members for select to authenticated
  using (user_id = auth.uid() or public.is_plan_creator(plan_id) or public.is_inside_unlocked(plan_id));
create policy "join" on public.plan_members for insert to authenticated
  with check (user_id = auth.uid() and estado = (select case when tipo = 'dos' then 'postulante' else 'motivado' end from public.plans where id = plan_id));
create policy "creator_chooses" on public.plan_members for update to authenticated
  using (public.is_plan_creator(plan_id)) with check (estado = 'elegido');
create policy "leave" on public.plan_members for delete to authenticated
  using (user_id = auth.uid() and estado <> 'elegido' and not public.is_plan_creator(plan_id));

-- Etiquetas propias; votos solo a quien compartió un plan desbloqueado contigo
create policy "own_insert" on public.profile_tags for insert to authenticated with check (user_id = auth.uid());
create policy "own_delete" on public.profile_tags for delete to authenticated using (user_id = auth.uid());
create policy "vote" on public.tag_votes for insert to authenticated
  with check (voter_id = auth.uid() and public.shared_unlocked(voter_id, target_id));

-- ---------- Realtime ----------
-- plans lleva los conteos, así todos ven el progreso en vivo sin ver quién se anotó
alter publication supabase_realtime add table public.plans, public.tag_votes, public.activity;

-- ---------- Datos de ejemplo ----------
insert into public.tags (slug, nombre) values
  ('show', 'Bueno pa’ pegarse el show'),
  ('juegos', 'Bueno pa’ los juegos de mesa'),
  ('cuentos', 'Con más cuentos que Papelucho'),
  ('copete', 'Bueno pa’l copete'),
  ('tequilazos', 'Rey de los tequilazos'),
  ('pasos', 'Activador de pasos prohibidos'),
  ('bajon', 'Bueno pa’l bajón'),
  ('ultimo', 'El último en irse'),
  ('dj', 'DJ no oficial');
insert into public.profiles (id, handle) values
  (gen_random_uuid(), 'cami'),
  (gen_random_uuid(), 'mati'),
  (gen_random_uuid(), 'javi'),
  (gen_random_uuid(), 'fran'),
  (gen_random_uuid(), 'nico'),
  (gen_random_uuid(), 'sofi'),
  (gen_random_uuid(), 'vale'),
  (gen_random_uuid(), 'benja'),
  (gen_random_uuid(), 'coni'),
  (gen_random_uuid(), 'tomi'),
  (gen_random_uuid(), 'pancha'),
  (gen_random_uuid(), 'seba');
insert into public.contacts (user_id, contacto) select id, '@' || handle || '.demo' from public.profiles;
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Tarde de hamburguesas', 'Probar la hamburguesería nueva y después ver qué sale.', 'Viernes en la tarde', 'Providencia', 'grupal', 'plan', 4, 'linear-gradient(135deg, #ff7a18, #ffe14d)', (select id from public.profiles where handle = 'javi'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), 'https://chat.whatsapp.com/EJEMPLO-hamburguesas');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), (select id from public.profiles where handle = 'cami'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), (select id from public.profiles where handle = 'mati'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), (select id from public.profiles where handle = 'fran'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Viernes de chela', 'After office en una terraza. Llegar cuando se pueda.', 'Viernes 19:00', 'Barrio Italia', 'grupal', 'plan', 5, 'linear-gradient(135deg, #ff2d95, #7b2dff)', (select id from public.profiles where handle = 'nico'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Viernes de chela'), 'https://chat.whatsapp.com/EJEMPLO-chela');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Viernes de chela'), (select id from public.profiles where handle = 'sofi'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Viernes de chela'), (select id from public.profiles where handle = 'vale'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Viernes de chela'), (select id from public.profiles where handle = 'benja'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Carrete reggaetonero', 'Previa y después a bailar perreo hasta que cierren.', 'Sábado en la noche', 'Bellavista', 'grupal', 'plan', 4, 'linear-gradient(135deg, #7b2dff, #2de2ff)', (select id from public.profiles where handle = 'cami'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Carrete reggaetonero'), 'https://chat.whatsapp.com/EJEMPLO-reggaeton');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Carrete reggaetonero'), (select id from public.profiles where handle = 'coni'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Juegos de mesa y chelas', 'Catán, Dixit y lo que traigan. Pongo la casa.', 'Sábado 18:00', 'Ñuñoa', 'grupal', 'plan', 4, 'linear-gradient(135deg, #2de2ff, #b6ff5c)', (select id from public.profiles where handle = 'tomi'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Juegos de mesa y chelas'), 'https://chat.whatsapp.com/EJEMPLO-juegos');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Tacos de a dos', 'Busco compañía para probar una taquería. Yo invito el primer taco.', 'Domingo', 'Lastarria', 'dos', 'plan', 2, 'linear-gradient(135deg, #ff9be0, #ff2d95)', (select id from public.profiles where handle = 'pancha'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tacos de a dos'), (select id from public.profiles where handle = 'seba'), 'postulante');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tacos de a dos'), (select id from public.profiles where handle = 'mati'), 'postulante');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tacos de a dos'), (select id from public.profiles where handle = 'javi'), 'postulante');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Café y conversa', 'Un café tranqui para conocer gente nueva.', 'Domingo en la mañana', 'Santiago Centro', 'dos', 'plan', 2, 'linear-gradient(135deg, #ffe14d, #ff7a18)', (select id from public.profiles where handle = 'vale'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Café y conversa'), (select id from public.profiles where handle = 'nico'), 'postulante');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Piño para el concierto', 'Tengo entrada a cancha y nadie con quién ir. Juntémonos antes.', 'Sábado 20:00', 'Estadio', 'grupal', 'concierto', 6, 'linear-gradient(135deg, #ff2d95, #7b2dff)', (select id from public.profiles where handle = 'seba'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Piño para el concierto'), 'https://chat.whatsapp.com/EJEMPLO-concierto');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Piño para el concierto'), (select id from public.profiles where handle = 'fran'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Piño para el concierto'), (select id from public.profiles where handle = 'benja'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Equipo pa’ la hackatón', 'Busco 3 personas para la maratón de código. Front, back o diseño.', 'Fin de semana', 'Providencia', 'grupal', 'hackaton', 4, 'linear-gradient(135deg, #2de2ff, #7b2dff)', (select id from public.profiles where handle = 'mati'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Equipo pa’ la hackatón'), 'https://chat.whatsapp.com/EJEMPLO-hackaton');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Equipo pa’ la hackatón'), (select id from public.profiles where handle = 'tomi'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, fondo, creador_id) values ('Stand-up en grupo', 'Show de stand-up el jueves. Más risas si vamos varios.', 'Jueves 21:00', 'Providencia', 'grupal', 'standup', 3, 'linear-gradient(135deg, #ffe14d, #ff2d95)', (select id from public.profiles where handle = 'sofi'));
insert into public.plan_links (plan_id, whatsapp_link) values ((select id from public.plans where titulo = 'Stand-up en grupo'), 'https://chat.whatsapp.com/EJEMPLO-standup');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Stand-up en grupo'), (select id from public.profiles where handle = 'coni'), 'motivado');
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'cami'), 'pasos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'mati'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'javi'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'fran'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'nico'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'sofi'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'vale'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'benja'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'pasos', (select id from public.profiles where handle = 'coni'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'cami'), 'show');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'show', (select id from public.profiles where handle = 'mati'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'show', (select id from public.profiles where handle = 'javi'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'cami'), 'show', (select id from public.profiles where handle = 'fran'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'mati'), 'tequilazos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'tequilazos', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'tequilazos', (select id from public.profiles where handle = 'javi'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'tequilazos', (select id from public.profiles where handle = 'fran'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'tequilazos', (select id from public.profiles where handle = 'nico'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'tequilazos', (select id from public.profiles where handle = 'sofi'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'mati'), 'juegos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'juegos', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'mati'), 'juegos', (select id from public.profiles where handle = 'javi'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'javi'), 'bajon');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'javi'), 'bajon', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'javi'), 'bajon', (select id from public.profiles where handle = 'mati'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'javi'), 'bajon', (select id from public.profiles where handle = 'fran'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'javi'), 'ultimo');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'javi'), 'ultimo', (select id from public.profiles where handle = 'cami'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'fran'), 'dj');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'fran'), 'dj', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'fran'), 'dj', (select id from public.profiles where handle = 'mati'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'fran'), 'dj', (select id from public.profiles where handle = 'javi'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'fran'), 'dj', (select id from public.profiles where handle = 'nico'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'nico'), 'copete');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'nico'), 'copete', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'nico'), 'copete', (select id from public.profiles where handle = 'mati'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'sofi'), 'cuentos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'sofi'), 'cuentos', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'sofi'), 'cuentos', (select id from public.profiles where handle = 'mati'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'sofi'), 'cuentos', (select id from public.profiles where handle = 'javi'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'vale'), 'juegos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'vale'), 'juegos', (select id from public.profiles where handle = 'cami'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'benja'), 'ultimo');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'benja'), 'ultimo', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'benja'), 'ultimo', (select id from public.profiles where handle = 'mati'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'coni'), 'pasos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'coni'), 'pasos', (select id from public.profiles where handle = 'cami'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'tomi'), 'juegos');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'tomi'), 'juegos', (select id from public.profiles where handle = 'cami'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'tomi'), 'juegos', (select id from public.profiles where handle = 'mati'));
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'tomi'), 'juegos', (select id from public.profiles where handle = 'javi'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'pancha'), 'show');
insert into public.tag_votes (target_id, tag, voter_id) values ((select id from public.profiles where handle = 'pancha'), 'show', (select id from public.profiles where handle = 'cami'));
insert into public.profile_tags (user_id, tag) values ((select id from public.profiles where handle = 'seba'), 'copete');
