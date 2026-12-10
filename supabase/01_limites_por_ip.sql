-- PSiNUSAL · Fallo 3: límites de intentos por IP en lugar de globales
-- Antes: 8 PIN fallidos (de quien sea) bloqueaban el panel de administración a todos 15 min,
--        y 30 códigos de invitación erróneos (de quien sea) impedían entrar a todos los docentes 10 min.
-- Ahora: cada IP tiene su propio contador; además hay un tope global más alto como red de seguridad.

-- 1) IP del cliente (la pone Cloudflare en cf-connecting-ip; si falta, el primer x-forwarded-for)
create or replace function public._client_ip()
returns text language sql stable set search_path = '' as $$
  select coalesce(
    nullif(trim(nullif(current_setting('request.headers', true), '')::json->>'cf-connecting-ip'), ''),
    nullif(trim(split_part(nullif(current_setting('request.headers', true), '')::json->>'x-forwarded-for', ',', 1)), ''),
    'unknown')
$$;
revoke execute on function public._client_ip() from public, anon, authenticated;

-- 2) Intentos fallidos de invitación: se guarda la IP (y se añade clave primaria)
alter table public.sim_invite_fails add column if not exists ip text;
alter table public.sim_invite_fails add column if not exists id bigint generated always as identity;
alter table public.sim_invite_fails add primary key (id);
create index if not exists sim_invite_fails_ip_at_idx on public.sim_invite_fails (ip, at);

-- ¿Está frenada esta IP? 15 fallos por IP en 10 min, o 60 en total (red de seguridad)
create or replace function public._invite_throttled()
returns boolean language plpgsql security definer set search_path = 'public' as $$
declare v text := public._client_ip();
begin
  delete from public.sim_invite_fails where at < now() - interval '1 hour';
  return (select count(*) from public.sim_invite_fails where ip = v and at > now() - interval '10 minutes') >= 15
      or (select count(*) from public.sim_invite_fails where at > now() - interval '10 minutes') >= 60;
end $$;
create or replace function public._invite_fail()
returns void language sql security definer set search_path = 'public' as $$
  insert into public.sim_invite_fails(ip) values (public._client_ip())
$$;
revoke execute on function public._invite_throttled() from public, anon, authenticated;
revoke execute on function public._invite_fail() from public, anon, authenticated;

-- invite_check: igual que antes salvo las dos líneas del límite
CREATE OR REPLACE FUNCTION public.invite_check(p_code text, p_device text)
 RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare i public.sim_invites; n int; known boolean;
begin
  if not exists(select 1 from public.sim_invites where revoked_at is null and (expires_at is null or expires_at > now()) and not test) then
    return json_build_object('ok', true, 'open', true);
  end if;
  if coalesce(trim(p_code),'') = '' then return json_build_object('ok', false, 'reason', 'none'); end if;
  if p_device is null or length(p_device) < 6 or length(p_device) > 64 then
    return json_build_object('ok', false, 'reason', 'invalid');
  end if;
  if public._invite_throttled() then return json_build_object('ok', false, 'reason', 'busy'); end if;
  select * into i from public.sim_invites where code = upper(trim(p_code));
  if i is null then perform public._invite_fail(); return json_build_object('ok', false, 'reason', 'invalid'); end if;
  if i.revoked_at is not null then return json_build_object('ok', false, 'reason', 'revoked'); end if;
  if i.expires_at is not null and i.expires_at < now() then return json_build_object('ok', false, 'reason', 'expired'); end if;
  select exists(select 1 from public.sim_invite_devices where invite_id = i.id and device_id = p_device) into known;
  if not known then
    select count(*) into n from public.sim_invite_devices where invite_id = i.id;
    if n >= i.max_devices then return json_build_object('ok', false, 'reason', 'full', 'max', i.max_devices); end if;
    insert into public.sim_invite_devices(invite_id, device_id) values (i.id, p_device);
  else
    update public.sim_invite_devices set last_seen = now() where invite_id = i.id and device_id = p_device;
  end if;
  return json_build_object('ok', true, 'label', i.label, 'expires_at', i.expires_at, 'cfg', i.cfg);
end $function$;

-- account_redeem: igual que antes salvo las dos líneas del límite
CREATE OR REPLACE FUNCTION public.account_redeem(p_code text, p_name text DEFAULT NULL::text)
 RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions'
AS $function$
declare uid uuid := auth.uid(); i public.sim_invites; t public.teacher_accounts; n int; em text; nm text := trim(public._clean_name(p_name));
begin
  if uid is null then return json_build_object('ok', false, 'reason', 'auth'); end if;
  if nm is not null and length(nm) < 2 then return json_build_object('ok', false, 'reason', 'name'); end if;
  select * into t from public.teacher_accounts where user_id = uid;
  if t.user_id is not null then
    if t.status <> 'active' then return json_build_object('ok', false, 'reason', 'account_revoked'); end if;
    if nm is not null then update public.teacher_accounts set display_name = nm where user_id = uid; end if;
    return json_build_object('ok', true, 'already', true);
  end if;
  if coalesce(trim(p_code),'') = '' then return json_build_object('ok', false, 'reason', 'invalid'); end if;
  if public._invite_throttled() then return json_build_object('ok', false, 'reason', 'busy'); end if;
  select * into i from public.sim_invites where code = upper(trim(p_code));
  if i.id is null or i.test then perform public._invite_fail(); return json_build_object('ok', false, 'reason', 'invalid'); end if;
  if i.revoked_at is not null then return json_build_object('ok', false, 'reason', 'revoked'); end if;
  if i.expires_at is not null and i.expires_at < now() then return json_build_object('ok', false, 'reason', 'expired'); end if;
  select count(*) into n from public.teacher_accounts where invite_id = i.id and status = 'active';
  if n >= i.max_accounts then return json_build_object('ok', false, 'reason', 'full', 'max', i.max_accounts); end if;
  select email into em from auth.users where id = uid;
  insert into public.teacher_accounts(user_id, email, invite_id, display_name) values (uid, em, i.id, nm);
  return json_build_object('ok', true, 'label', i.label);
end $function$;

-- 3) PIN de administrador: fallos por IP (8 en 15 min) y tope global (30 en 15 min)
create table if not exists public.ecg_pin_fails (
  id bigint generated always as identity primary key,
  ip text not null,
  at timestamptz not null default now()
);
create index if not exists ecg_pin_fails_ip_at_idx on public.ecg_pin_fails (ip, at);
alter table public.ecg_pin_fails enable row level security;
revoke all on public.ecg_pin_fails from anon, authenticated;

CREATE OR REPLACE FUNCTION public.ecg_pin_ok(p_pin text)
 RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions'
AS $function$
declare a public.ecg_admin; v text := public._client_ip();
begin
  select * into a from public.ecg_admin where id = 1;
  if a is null then return false; end if;
  delete from public.ecg_pin_fails where at < now() - interval '1 day';
  if (select count(*) from public.ecg_pin_fails where ip = v and at > now() - interval '15 minutes') >= 8
     or (select count(*) from public.ecg_pin_fails where at > now() - interval '15 minutes') >= 30 then
    raise exception 'Demasiados intentos. Vuelve a probar en unos minutos.';
  end if;
  if a.pin_hash = crypt(coalesce(p_pin,''), a.pin_hash) then
    delete from public.ecg_pin_fails where ip = v;
    return true;
  end if;
  insert into public.ecg_pin_fails(ip) values (v);
  return false;
end $function$;
-- se libera el bloqueo global antiguo (las columnas failed / locked_until dejan de usarse)
update public.ecg_admin set failed = 0, locked_until = null where id = 1;
