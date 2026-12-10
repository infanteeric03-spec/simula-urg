-- PSiNUSAL · Fallo 2, fase A: base para canales privados con admisión en el servidor.
-- Aditivo: no cambia ninguna función que use hoy la app. Los canales públicos siguen funcionando.
-- Temas (topics) de Realtime de cada sala XXXX:
--   psn:XXXX:down      docente -> clase     (envía: docente; reciben: estudiantes admitidos)
--   psn:XXXX:up        estudiantes -> docente (envían: estudiantes de la sala; recibe: docente)
--   psn:XXXX:u:<uid>   docente -> un estudiante (privado: chat, audio, respuesta de admisión)

-- 1) Quién es el docente de la sala: su usuario de Supabase (anónimo o con cuenta)
alter table public.sim_rooms add column if not exists owner_uid uuid;

-- 2) Miembros (estudiantes) de cada sala
create table if not exists public.sim_room_members (
  code text not null,
  uid uuid not null,
  status text not null default 'pending' check (status in ('pending','ok','denied')),
  name text not null default '',
  joined_at timestamptz not null default now(),
  seen_at timestamptz not null default now(),
  primary key (code, uid)
);
alter table public.sim_room_members enable row level security;
revoke all on public.sim_room_members from anon, authenticated;

-- intentos de entrar en salas que no existen (para no poder probar códigos a ciegas)
create table if not exists public.sim_join_fails (
  id bigint generated always as identity primary key,
  ip text not null,
  at timestamptz not null default now()
);
create index if not exists sim_join_fails_ip_at_idx on public.sim_join_fails (ip, at);
alter table public.sim_join_fails enable row level security;
revoke all on public.sim_join_fails from anon, authenticated;

-- 3) ¿Sala viva? (mismo criterio que sala_check)
create or replace function public._sala_alive(r public.sim_rooms)
returns boolean language sql stable set search_path = '' as $$
  select r.code is not null and (r.last_seen > now() - interval '30 minutes'
         or (r.starts_at is not null and r.starts_at + interval '3 hours' > now()))
$$;
revoke execute on function public._sala_alive(public.sim_rooms) from public, anon, authenticated;

-- 4) Al registrar o reservar la sala (cambia last_seen) se apunta el usuario del docente.
--    Si cambia el dueño o la sala estaba muerta, se vacía la lista de estudiantes admitidos.
create or replace function public._sim_rooms_owner_uid()
returns trigger language plpgsql security definer set search_path = 'public' as $$
declare u uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    new.owner_uid := u;
    delete from public.sim_room_members where code = new.code;
    return new;
  end if;
  if new.owner is distinct from old.owner or not public._sala_alive(old) then
    delete from public.sim_room_members where code = new.code;
    new.owner_uid := case when new.last_seen is distinct from old.last_seen then u end;
  elsif new.last_seen is distinct from old.last_seen and u is not null then
    new.owner_uid := u;
  end if;
  return new;
end $$;
revoke execute on function public._sim_rooms_owner_uid() from public, anon, authenticated;
drop trigger if exists sim_rooms_owner_uid on public.sim_rooms;
create trigger sim_rooms_owner_uid before insert or update on public.sim_rooms
  for each row execute function public._sim_rooms_owner_uid();

create or replace function public._sim_rooms_gone()
returns trigger language plpgsql security definer set search_path = 'public' as $$
begin delete from public.sim_room_members where code = old.code; return null; end $$;
revoke execute on function public._sim_rooms_gone() from public, anon, authenticated;
drop trigger if exists sim_rooms_gone on public.sim_rooms;
create trigger sim_rooms_gone after delete on public.sim_rooms
  for each row execute function public._sim_rooms_gone();

-- ¿El usuario actual es el docente de esta sala viva?
create or replace function public._sala_is_teacher(p_code text)
returns boolean language sql stable security definer set search_path = 'public' as $$
  select exists(select 1 from public.sim_rooms r where r.code = p_code and r.owner_uid = auth.uid()
                and auth.uid() is not null and public._sala_alive(r))
$$;
revoke execute on function public._sala_is_teacher(text) from public, anon, authenticated;

-- 5) Estudiante: pedir entrar / consultar su estado
create or replace function public.sala_join(p_code text, p_name text default null)
returns json language plpgsql security definer set search_path = 'public' as $$
declare u uuid := auth.uid(); r public.sim_rooms; m public.sim_room_members; v text := public._client_ip();
  nm text := left(regexp_replace(coalesce(p_name,''), '[\u0000-\u001f<>]', '', 'g'), 24);
begin
  if u is null then return json_build_object('ok', false, 'reason', 'auth'); end if;
  if p_code is null or p_code !~ '^[0-9]{4}$' then return json_build_object('ok', false, 'reason', 'invalid'); end if;
  delete from public.sim_join_fails where at < now() - interval '1 hour';
  if (select count(*) from public.sim_join_fails where ip = v and at > now() - interval '10 minutes') >= 20
     or (select count(*) from public.sim_join_fails where at > now() - interval '10 minutes') >= 300 then
    return json_build_object('ok', false, 'reason', 'busy');
  end if;
  select * into r from public.sim_rooms where code = p_code;
  if not found or not public._sala_alive(r) then
    insert into public.sim_join_fails(ip) values (v);
    return json_build_object('ok', false, 'reason', 'invalid');
  end if;
  if r.starts_at is not null and r.starts_at > now() then
    return json_build_object('ok', false, 'reason', 'early', 'starts', (extract(epoch from r.starts_at)*1000)::bigint,
                             'now', (extract(epoch from now())*1000)::bigint);
  end if;
  if public._sala_is_teacher(p_code) then return json_build_object('ok', true, 'status', 'teacher'); end if;
  insert into public.sim_room_members(code, uid, status, name)
    values (p_code, u, case when r.adm then 'pending' else 'ok' end, trim(nm))
  on conflict (code, uid) do update set
    seen_at = now(),
    name = case when trim(nm) <> '' then trim(nm) else public.sim_room_members.name end,
    -- quien fue rechazado puede volver a pedirlo (igual que hoy); si ya no hay admisión, entra
    status = case when not r.adm then 'ok'
                  when public.sim_room_members.status = 'denied' then 'pending'
                  else public.sim_room_members.status end
  returning * into m;
  return json_build_object('ok', true, 'status', m.status, 'adm', r.adm,
                           'teacher', r.owner_uid is not null and r.last_seen > now() - interval '3 minutes');
end $$;

create or replace function public.sala_join_status(p_code text)
returns json language plpgsql security definer set search_path = 'public' as $$
declare u uuid := auth.uid(); r public.sim_rooms; m public.sim_room_members;
begin
  if u is null then return json_build_object('ok', false, 'reason', 'auth'); end if;
  select * into r from public.sim_rooms where code = p_code;
  if not found or not public._sala_alive(r) then return json_build_object('ok', false, 'reason', 'invalid'); end if;
  update public.sim_room_members set seen_at = now() where code = p_code and uid = u returning * into m;
  if m.uid is null then return json_build_object('ok', false, 'reason', 'none'); end if;
  return json_build_object('ok', true, 'status', m.status,
                           'teacher', r.owner_uid is not null and r.last_seen > now() - interval '3 minutes');
end $$;

-- 6) Docente: ver pendientes y admitir / rechazar / expulsar
create or replace function public.sala_members(p_code text)
returns json language plpgsql security definer set search_path = 'public' as $$
begin
  if not public._sala_is_teacher(p_code) then return null; end if;
  return coalesce((select json_agg(json_build_object('uid', uid, 'status', status, 'name', name,
                    'joined_at', joined_at, 'seen_at', seen_at) order by joined_at)
                   from public.sim_room_members where code = p_code and seen_at > now() - interval '12 hours'), '[]'::json);
end $$;

create or replace function public.sala_admit(p_code text, p_uid uuid, p_ok boolean)
returns boolean language plpgsql security definer set search_path = 'public' as $$
begin
  if not public._sala_is_teacher(p_code) then return false; end if;
  update public.sim_room_members set status = case when p_ok then 'ok' else 'denied' end
   where code = p_code and (p_uid is null and status = 'pending' or uid = p_uid);   -- p_uid null = admitir todos los pendientes
  return found;
end $$;

-- 7) Permisos de los canales privados psn:* (solo se aplican a canales privados)
create or replace function public.psn_rt_can(p_topic text, p_write boolean)
returns boolean language plpgsql stable security definer set search_path = 'public' as $$
declare u uuid := auth.uid(); c text; k text; t text; st text; r public.sim_rooms;
begin
  if u is null or p_topic is null or split_part(p_topic, ':', 1) <> 'psn' then return false; end if;
  c := split_part(p_topic, ':', 2); k := split_part(p_topic, ':', 3); t := split_part(p_topic, ':', 4);
  if c !~ '^[0-9]{4}$' then return false; end if;
  if c = '1303' and k = 'down' and not p_write then return true; end if;   -- sala de pruebas: sin docente
  select * into r from public.sim_rooms where code = c;
  if not found or not public._sala_alive(r) then return false; end if;
  if r.owner_uid = u then
    return k in ('down','up') or (k = 'u' and t <> '');                    -- el docente: todo en su sala
  end if;
  select status into st from public.sim_room_members where code = c and uid = u;
  if st is null then return false; end if;
  if k = 'down' then return not p_write and st = 'ok'; end if;              -- solo recibir, y solo admitidos
  if k = 'up'   then return p_write and st in ('ok','pending'); end if;     -- solo enviar (pendientes: pedir entrada)
  if k = 'u'    then return not p_write and t = u::text; end if;            -- su canal privado: solo recibir
  return false;
end $$;
revoke execute on function public.psn_rt_can(text, boolean) from public, anon;
grant execute on function public.psn_rt_can(text, boolean) to authenticated;

drop policy if exists psn_rt_select on realtime.messages;
create policy psn_rt_select on realtime.messages for select to authenticated
  using (realtime.messages.extension in ('broadcast','presence') and public.psn_rt_can((select realtime.topic()), false));
drop policy if exists psn_rt_insert on realtime.messages;
create policy psn_rt_insert on realtime.messages for insert to authenticated
  with check (realtime.messages.extension in ('broadcast','presence') and public.psn_rt_can((select realtime.topic()), true));

-- solo usuarios con sesión (anónima o con cuenta) pueden llamar a las funciones nuevas
revoke execute on function public.sala_join(text, text) from public, anon;
revoke execute on function public.sala_join_status(text) from public, anon;
revoke execute on function public.sala_members(text) from public, anon;
revoke execute on function public.sala_admit(text, uuid, boolean) from public, anon;
grant execute on function public.sala_join(text, text), public.sala_join_status(text), public.sala_members(text),
  public.sala_admit(text, uuid, boolean) to authenticated;
