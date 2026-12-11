-- Cada estudiante usa su propio canal de subida (psn:XXXX:up:<uid>), así no puede suplantar a otro.
-- Realtime exige poder leer un canal para unirse a él: el estudiante lee y escribe solo SU canal de subida.
-- Los estudiantes pendientes no usan Realtime: preguntan su estado con sala_join_status().
create or replace function public.psn_rt_can(p_topic text, p_write boolean)
returns boolean language plpgsql stable security definer set search_path = 'public' as $$
declare u uuid := auth.uid(); c text; k text; t text; st text; r public.sim_rooms;
begin
  if u is null or p_topic is null or split_part(p_topic, ':', 1) <> 'psn' then return false; end if;
  c := split_part(p_topic, ':', 2); k := split_part(p_topic, ':', 3); t := split_part(p_topic, ':', 4);
  if c !~ '^[0-9]{4}$' then return false; end if;
  if c = '1303' and k = 'down' and t = '' and not p_write then return true; end if;
  select * into r from public.sim_rooms where code = c;
  if not found or not public._sala_alive(r) then return false; end if;
  if r.owner_uid = u then
    return (k = 'down' and t = '') or (k in ('up','u') and t ~ '^[0-9a-f-]{36}$');
  end if;
  select status into st from public.sim_room_members where code = c and uid = u;
  if st is distinct from 'ok' then return false; end if;
  if k = 'down' and t = '' then return not p_write; end if;
  if k = 'up'   then return t = u::text; end if;
  if k = 'u'    then return not p_write and t = u::text; end if;
  return false;
end $$;
