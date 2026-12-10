-- Buscarrete: schema completo para Supabase
-- Pégalo entero en el SQL Editor de tu proyecto y ejecútalo una vez.
-- Crea tablas, reglas de desbloqueo y niveles (triggers), RLS en modo mock,
-- Realtime y datos de ejemplo.

-- Para correrlo de nuevo desde cero, descomenta:
-- drop table if exists public.activity, public.tag_votes, public.profile_tags, public.tags, public.plan_members, public.plans, public.profiles cascade;

-- ---------- Perfiles ----------
-- Login simulado: no hay Supabase Auth. Se guarda un hash del correo, nunca el correo.
create table public.profiles (
  id uuid primary key default gen_random_uuid(),
  email_hash text unique not null,
  handle text unique not null check (handle ~ '^[a-z0-9_.]{2,20}$'),
  contacto text,                                   -- IG o WhatsApp; se muestra solo al hacer match
  created_at timestamptz not null default now()
);

-- ---------- Planes ----------
create table public.plans (
  id uuid primary key default gen_random_uuid(),
  titulo text not null check (char_length(titulo) between 3 and 60),
  descripcion text check (char_length(descripcion) <= 400),
  cuando text not null,                            -- "Viernes 19:00", "Sábado en la noche"
  lugar text not null,
  tipo text not null check (tipo in ('grupal', 'dos')),
  categoria text not null default 'plan'
    check (categoria in ('plan', 'concierto', 'festival', 'hackaton', 'anime', 'partido', 'standup')),
  min_personas smallint not null default 4 check (min_personas between 2 and 50),
  whatsapp_link text,                              -- se revela al desbloquear (grupales)
  fondo text not null default 'linear-gradient(135deg, #ff2d95, #7b2dff)',
  creador_id uuid not null references public.profiles (id) on delete cascade,
  desbloqueado_at timestamptz,
  created_at timestamptz not null default now(),
  check (tipo = 'grupal' or min_personas = 2)
);

-- motivado: se sumó a un plan grupal (o es quien creó el plan)
-- postulante: se postuló a un plan de a dos
-- elegido: postulante que quien creó el plan eligió
create table public.plan_members (
  plan_id uuid not null references public.plans (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  estado text not null check (estado in ('motivado', 'postulante', 'elegido')),
  created_at timestamptz not null default now(),
  primary key (plan_id, user_id)
);
create index plan_members_user_idx on public.plan_members (user_id);

-- ---------- Etiquetas ----------
create table public.tags (
  slug text primary key,
  nombre text not null
);
create table public.profile_tags (
  user_id uuid not null references public.profiles (id) on delete cascade,
  tag text not null references public.tags (slug),
  primary key (user_id, tag)
);
-- Solo suman, nunca restan: no hay votos negativos.
create table public.tag_votes (
  target_id uuid not null,
  tag text not null,
  voter_id uuid not null references public.profiles (id) on delete cascade,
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

-- ---------- Reglas (triggers) ----------
create function public.handle_of(uid uuid) returns text
language sql stable security definer set search_path = public
as $$ select '@' || handle from public.profiles where id = uid $$;

-- Quien crea el plan cuenta como el primer motivado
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

-- Desbloqueo: grupal al llegar al mínimo de motivados; de a dos al elegir compañía
create function public.on_member_change() returns trigger
language plpgsql security definer set search_path = public
as $$
declare p public.plans; n int;
begin
  select * into p from public.plans where id = new.plan_id;
  if tg_op = 'INSERT' and new.user_id <> p.creador_id then
    insert into public.activity (tipo, texto) values ('sumado',
      case when new.estado = 'postulante' then 'Alguien se postuló a «' || p.titulo || '»'
           else 'Se sumó un motivado a «' || p.titulo || '»' end);
  end if;
  if p.desbloqueado_at is null then
    if p.tipo = 'grupal' then
      select count(*) into n from public.plan_members where plan_id = p.id and estado = 'motivado';
      if n >= p.min_personas then
        update public.plans set desbloqueado_at = now() where id = p.id;
        insert into public.activity (tipo, texto) values ('desbloqueo', 'Se desbloqueó «' || p.titulo || '»');
      end if;
    elsif new.estado = 'elegido' then
      update public.plans set desbloqueado_at = now() where id = p.id;
      insert into public.activity (tipo, texto) values ('match', 'Hubo match en «' || p.titulo || '»');
    end if;
  end if;
  return new;
end $$;
create trigger member_change after insert or update on public.plan_members
  for each row execute function public.on_member_change();

-- Validar un plan de a dos: solo quien lo creó elige, y solo a un postulante
create function public.before_member_update() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if new.estado = 'elegido' and old.estado <> 'postulante' then
    raise exception 'Solo se puede elegir a un postulante';
  end if;
  if new.estado = 'elegido' and exists (select 1 from public.plan_members where plan_id = new.plan_id and estado = 'elegido') then
    raise exception 'Este plan ya tiene compañía elegida';
  end if;
  return new;
end $$;
create trigger member_before_update before update on public.plan_members
  for each row execute function public.before_member_update();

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
-- ⚠️ MODO MOCK: el login es simulado, así que todo es legible y escribible con la anon key
-- (incluidos links de WhatsApp y contactos). Sirve para la demo de la hackatón, no para
-- producción: ver README, sección "Pasar a producción".
alter table public.profiles enable row level security;
alter table public.plans enable row level security;
alter table public.plan_members enable row level security;
alter table public.tags enable row level security;
alter table public.profile_tags enable row level security;
alter table public.tag_votes enable row level security;
alter table public.activity enable row level security;

create policy "mock_all" on public.profiles for all using (true) with check (true);
create policy "mock_all" on public.plans for all using (true) with check (true);
create policy "mock_all" on public.plan_members for all using (true) with check (true);
create policy "read_all" on public.tags for select using (true);
create policy "mock_all" on public.profile_tags for all using (true) with check (true);
-- votos: solo insertar (nunca restan)
create policy "read_all" on public.tag_votes for select using (true);
create policy "insert_only" on public.tag_votes for insert with check (true);
create policy "read_all" on public.activity for select using (true);

-- ---------- Realtime ----------
alter publication supabase_realtime add table public.plans, public.plan_members, public.tag_votes, public.activity;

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
insert into public.profiles (email_hash, handle, contacto) values
  (encode(sha256(convert_to('cami@demo.cl', 'UTF8')), 'hex'), 'cami', '@cami.demo'),
  (encode(sha256(convert_to('mati@demo.cl', 'UTF8')), 'hex'), 'mati', '@mati.demo'),
  (encode(sha256(convert_to('javi@demo.cl', 'UTF8')), 'hex'), 'javi', '@javi.demo'),
  (encode(sha256(convert_to('fran@demo.cl', 'UTF8')), 'hex'), 'fran', '@fran.demo'),
  (encode(sha256(convert_to('nico@demo.cl', 'UTF8')), 'hex'), 'nico', '@nico.demo'),
  (encode(sha256(convert_to('sofi@demo.cl', 'UTF8')), 'hex'), 'sofi', '@sofi.demo'),
  (encode(sha256(convert_to('vale@demo.cl', 'UTF8')), 'hex'), 'vale', '@vale.demo'),
  (encode(sha256(convert_to('benja@demo.cl', 'UTF8')), 'hex'), 'benja', '@benja.demo'),
  (encode(sha256(convert_to('coni@demo.cl', 'UTF8')), 'hex'), 'coni', '@coni.demo'),
  (encode(sha256(convert_to('tomi@demo.cl', 'UTF8')), 'hex'), 'tomi', '@tomi.demo'),
  (encode(sha256(convert_to('pancha@demo.cl', 'UTF8')), 'hex'), 'pancha', '@pancha.demo'),
  (encode(sha256(convert_to('seba@demo.cl', 'UTF8')), 'hex'), 'seba', '@seba.demo');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Tarde de hamburguesas', 'Probar la hamburguesería nueva y después ver qué sale.', 'Viernes en la tarde', 'Providencia', 'grupal', 'plan', 4, 'https://chat.whatsapp.com/EJEMPLO-hamburguesas', 'linear-gradient(135deg, #ff7a18, #ffe14d)', (select id from public.profiles where handle = 'javi'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), (select id from public.profiles where handle = 'cami'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), (select id from public.profiles where handle = 'mati'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tarde de hamburguesas'), (select id from public.profiles where handle = 'fran'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Viernes de chela', 'After office en una terraza. Llegar cuando se pueda.', 'Viernes 19:00', 'Barrio Italia', 'grupal', 'plan', 5, 'https://chat.whatsapp.com/EJEMPLO-chela', 'linear-gradient(135deg, #ff2d95, #7b2dff)', (select id from public.profiles where handle = 'nico'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Viernes de chela'), (select id from public.profiles where handle = 'sofi'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Viernes de chela'), (select id from public.profiles where handle = 'vale'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Viernes de chela'), (select id from public.profiles where handle = 'benja'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Carrete reggaetonero', 'Previa y después a bailar perreo hasta que cierren.', 'Sábado en la noche', 'Bellavista', 'grupal', 'plan', 4, 'https://chat.whatsapp.com/EJEMPLO-reggaeton', 'linear-gradient(135deg, #7b2dff, #2de2ff)', (select id from public.profiles where handle = 'cami'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Carrete reggaetonero'), (select id from public.profiles where handle = 'coni'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Juegos de mesa y chelas', 'Catán, Dixit y lo que traigan. Pongo la casa.', 'Sábado 18:00', 'Ñuñoa', 'grupal', 'plan', 4, 'https://chat.whatsapp.com/EJEMPLO-juegos', 'linear-gradient(135deg, #2de2ff, #b6ff5c)', (select id from public.profiles where handle = 'tomi'));
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Tacos de a dos', 'Busco compañía para probar una taquería. Yo invito el primer taco.', 'Domingo', 'Lastarria', 'dos', 'plan', 2, null, 'linear-gradient(135deg, #ff9be0, #ff2d95)', (select id from public.profiles where handle = 'pancha'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tacos de a dos'), (select id from public.profiles where handle = 'seba'), 'postulante');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tacos de a dos'), (select id from public.profiles where handle = 'mati'), 'postulante');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Tacos de a dos'), (select id from public.profiles where handle = 'javi'), 'postulante');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Café y conversa', 'Un café tranqui para conocer gente nueva.', 'Domingo en la mañana', 'Santiago Centro', 'dos', 'plan', 2, null, 'linear-gradient(135deg, #ffe14d, #ff7a18)', (select id from public.profiles where handle = 'vale'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Café y conversa'), (select id from public.profiles where handle = 'nico'), 'postulante');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Piño para el concierto', 'Tengo entrada a cancha y nadie con quién ir. Juntémonos antes.', 'Sábado 20:00', 'Estadio', 'grupal', 'concierto', 6, 'https://chat.whatsapp.com/EJEMPLO-concierto', 'linear-gradient(135deg, #ff2d95, #7b2dff)', (select id from public.profiles where handle = 'seba'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Piño para el concierto'), (select id from public.profiles where handle = 'fran'), 'motivado');
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Piño para el concierto'), (select id from public.profiles where handle = 'benja'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Equipo pa’ la hackatón', 'Busco 3 personas para la maratón de código. Front, back o diseño.', 'Fin de semana', 'Providencia', 'grupal', 'hackaton', 4, 'https://chat.whatsapp.com/EJEMPLO-hackaton', 'linear-gradient(135deg, #2de2ff, #7b2dff)', (select id from public.profiles where handle = 'mati'));
insert into public.plan_members (plan_id, user_id, estado) values ((select id from public.plans where titulo = 'Equipo pa’ la hackatón'), (select id from public.profiles where handle = 'tomi'), 'motivado');
insert into public.plans (titulo, descripcion, cuando, lugar, tipo, categoria, min_personas, whatsapp_link, fondo, creador_id) values ('Stand-up en grupo', 'Show de stand-up el jueves. Más risas si vamos varios.', 'Jueves 21:00', 'Providencia', 'grupal', 'standup', 3, 'https://chat.whatsapp.com/EJEMPLO-standup', 'linear-gradient(135deg, #ffe14d, #ff2d95)', (select id from public.profiles where handle = 'sofi'));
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
