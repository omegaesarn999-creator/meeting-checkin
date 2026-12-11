-- 2026-12-11: data export for the private GitHub backup (migration checkin_backup_export)
-- The backup job (GitHub Actions in the private repo meeting-checkin-backup) calls mc_backup_export(key).
-- Only the sha256 of the key is stored here; the key itself lives as a GitHub Actions secret.
alter table checkin.settings add column if not exists backup_key_hash text;

create or replace function public.mc_backup_export(p_key text)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare h text; t text; out jsonb := '{}'; rows jsonb;
        hide text[] := array['line_token','line_secret','pass_hash','token_hash','device_id','sub_device','backup_key_hash'];
begin
  select backup_key_hash into h from settings where id = 1;
  if h is null or p_key is null or encode(digest(p_key, 'sha256'), 'hex') <> h then
    perform pg_sleep(1); raise exception 'bad_key';
  end if;
  for t in select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'checkin' and c.relkind = 'r' and c.relname not in ('admin_sessions', 'tyfcb_pending') order by 1 loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x) - $1 order by 1), ''[]''::jsonb) from checkin.%I x', t) into rows using hide;
    out := out || jsonb_build_object(t, rows);
  end loop;
  return jsonb_build_object('exported_at', now(), 'tables', out);
end $function$;

revoke all on function public.mc_backup_export(text) from public;
grant execute on function public.mc_backup_export(text) to anon, authenticated;
