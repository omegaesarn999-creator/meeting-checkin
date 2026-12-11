-- 2026-12-11: weekly device reset, flexible meeting dates, 05:00/07:00(+5)/07:20, admin pin, audit log
-- applied as migration checkin_weekly_reset_flex

alter table checkin.settings add column if not exists meeting_time time not null default '07:00';
update checkin.settings set checkin_open_time = '05:00', meeting_time = '07:00', start_time = '07:05',
  report_time = '07:20', radius_m = 100 where id = 1;

-- ---------- audit log (every admin change, kept in Supabase)
create table if not exists checkin.admin_log (
  id bigserial primary key,
  at timestamptz not null default now(),
  admin_name text,
  tbl text not null,
  op text not null,
  row_id bigint,
  old jsonb,
  new jsonb
);
create index if not exists admin_log_at on checkin.admin_log(at desc);
alter table checkin.admin_log enable row level security;

create or replace function checkin.check_admin(p_pass text)
 returns checkin.admins language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare a admins;
begin
  select ad.* into a from admin_sessions s join admins ad on ad.id = s.admin_id
  where s.token_hash = encode(digest(coalesce(p_pass, ''), 'sha256'), 'hex') and s.expires_at > now();
  if a.id is null then raise exception 'bad_password'; end if;
  perform set_config('checkin.admin_name', a.username, true);
  return a;
end $function$;

create or replace function checkin.log_change() returns trigger
 language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare who text := nullif(current_setting('checkin.admin_name', true), '');
        o jsonb; n jsonb; k text; od jsonb := '{}'; nd jsonb := '{}';
        hide text[] := array['line_token','line_secret','pass_hash','device_id','device_bound_at','sub_device','lat','lng'];
begin
  if who is null then return null; end if;
  if tg_op <> 'INSERT' then o := to_jsonb(old) - hide; end if;
  if tg_op <> 'DELETE' then n := to_jsonb(new) - hide; end if;
  if tg_op = 'UPDATE' then
    for k in select jsonb_object_keys(n) loop
      if (o->k) is distinct from (n->k) then od := od || jsonb_build_object(k, o->k); nd := nd || jsonb_build_object(k, n->k); end if;
    end loop;
    if nd = '{}'::jsonb then return null; end if;   -- e.g. only the phone binding changed
    nd := nd || jsonb_build_object('_ref', jsonb_strip_nulls(jsonb_build_object('meeting_id', n->'meeting_id', 'member_id', n->'member_id')));
    o := od; n := nd;
  end if;
  insert into admin_log(admin_name, tbl, op, row_id, old, new)
  values (who, tg_table_name, lower(tg_op), coalesce((n->>'id')::bigint, (o->>'id')::bigint), o, n);
  return null;
end $function$;

do $$ declare t text; begin
  foreach t in array array['attendance','meetings','members','settings','visitors','tyfcb','admins','warnings'] loop
    execute format('drop trigger if exists zz_admin_log on checkin.%I', t);
    execute format('create trigger zz_admin_log after insert or update or delete on checkin.%I for each row execute function checkin.log_change()', t);
  end loop;
end $$;

create or replace function public.mc_admin_log(p_pass text, p_limit int default 200)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
begin
  perform checkin.check_admin(p_pass);
  return (select coalesce(jsonb_agg(x order by x.at desc), '[]'::jsonb) from (
    select l.at, l.admin_name, l.tbl, l.op, l.old, l.new,
      (select name from members where id = coalesce((l.new->>'member_id')::bigint, (l.old->>'member_id')::bigint, (l.new->'_ref'->>'member_id')::bigint,
         case when l.tbl = 'members' then l.row_id end)) as member,
      (select checkin.thai_date(meeting_date) from meetings where id = coalesce((l.new->>'meeting_id')::bigint, (l.old->>'meeting_id')::bigint, (l.new->'_ref'->>'meeting_id')::bigint,
         case when l.tbl = 'meetings' then l.row_id end)) as meeting
    from admin_log l order by l.at desc limit least(greatest(coalesce(p_limit, 200), 1), 1000)) x);
end $function$;

-- ---------- weekly reset: after each meeting closes, every phone binding is cleared
create or replace function checkin.finalize(p_meeting bigint)
 returns void language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare m meetings; n int;
begin
  select * into m from meetings where id = p_meeting for update;
  if m.id is null or m.finalized_at is not null then return; end if;
  select count(*) into n from attendance where meeting_id = p_meeting;
  if n = 0 then
    update meetings set finalized_at = now(), cancelled = true where id = p_meeting;
    return;
  end if;
  insert into attendance(meeting_id, member_id, status)
  select p_meeting, mb.id, 'absent' from members mb
  where mb.active and not exists (select 1 from attendance a where a.meeting_id = p_meeting and a.member_id = mb.id);
  update meetings set finalized_at = now() where id = p_meeting;
  perform checkin.award_top3(p_meeting);
  perform checkin.issue_warnings(p_meeting);
  update members set device_id = null, device_bound_at = null where device_id is not null;
end $function$;

update checkin.members set device_id = null, device_bound_at = null where device_id is not null;

-- ---------- check-in page state: list = every active member not yet checked in this meeting
create or replace function public.mc_get_state(p_device text, p_lat double precision default null, p_lng double precision default null)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare s settings; m meetings; mem members; a attendance; v_status text; v_rank int; v_near boolean := true; v_dist double precision;
begin
  select * into s from settings where id = 1;
  if s.site_lat is not null then
    if p_lat is null or p_lng is null then v_near := null;
    else v_dist := checkin.dist_m(s.site_lat, s.site_lng, p_lat, p_lng); v_near := v_dist <= s.radius_m; end if;
  end if;
  m := checkin.ensure_meeting();
  if m.id is null or m.cancelled then v_status := 'no_meeting';
  elsif m.finalized_at is not null then v_status := 'closed';
  elsif not m.is_special and (now() at time zone 'Asia/Bangkok')::time < s.checkin_open_time then v_status := 'too_early';
  else v_status := 'open';
  end if;
  select * into mem from members where device_id = p_device;
  if mem.id is not null and m.id is not null then
    select * into a from attendance where meeting_id = m.id and member_id = mem.id;
    if a.checked_at is not null then
      select count(*) into v_rank from attendance where meeting_id = m.id and checked_at is not null and status in ('ontime','late') and checked_at <= a.checked_at;
    end if;
  end if;
  return jsonb_build_object(
    'org_name', s.org_name, 'now', now(), 'status', v_status,
    'date_text', checkin.thai_date((now() at time zone 'Asia/Bangkok')::date),
    'start_time', to_char(s.meeting_time, 'HH24:MI'), 'late_after', to_char(s.start_time, 'HH24:MI'),
    'close_time', to_char(s.report_time, 'HH24:MI'), 'open_time', to_char(s.checkin_open_time, 'HH24:MI'),
    'meeting_dow', s.meeting_dow, 'opened_at', m.opened_at, 'needs_location', s.site_lat is not null,
    'me', case when mem.id is not null then jsonb_build_object('id', mem.id, 'name', mem.name, 'active', mem.active) end,
    'checkin', case when a.id is not null then jsonb_build_object('status', a.status, 'checked_at', a.checked_at, 'late_minutes', a.late_minutes, 'rank', v_rank) end,
    'near', v_near, 'distance', round(v_dist), 'radius', s.radius_m,
    'members', case when mem.id is null and v_near is true then
      (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name), '[]'::jsonb)
       from members mb where mb.active
         and not exists (select 1 from attendance x where x.meeting_id = m.id and x.member_id = mb.id and x.status in ('ontime', 'late', 'sub'))) end,
    'sub_members', case when v_near is true then
      (select coalesce(jsonb_agg(jsonb_build_object('id', mb.id, 'name', mb.name) order by mb.name), '[]'::jsonb)
       from members mb where mb.active
         and not exists (select 1 from attendance x where x.meeting_id = m.id and x.member_id = mb.id)) end,
    'all_members', case when v_near is true then
      (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name), '[]'::jsonb)
       from members where active) end
  );
end $function$;

-- ---------- check in: a name tied to another phone can move to this phone if that person has not checked in yet this meeting
create or replace function public.mc_check_in(p_device text, p_member_id bigint default null, p_lat double precision default null, p_lng double precision default null)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare s settings; m meetings; mem members; a attendance; v_now timestamptz := now();
        v_dist double precision; v_cut timestamptz; v_status text; v_late int; v_rank int;
begin
  if p_device is null or length(p_device) < 16 or length(p_device) > 100 then
    return jsonb_build_object('ok', false, 'error', 'bad_device');
  end if;
  select * into s from settings where id = 1;
  m := checkin.ensure_meeting();
  if m.id is null or m.cancelled then return jsonb_build_object('ok', false, 'error', 'no_meeting'); end if;

  select * into mem from members where device_id = p_device;
  if mem.id is not null and not mem.active then
    return jsonb_build_object('ok', false, 'error', 'inactive');
  end if;
  if mem.id is not null then
    select * into a from attendance where meeting_id = m.id and member_id = mem.id;
    if a.id is not null and a.status <> 'sub' then
      select count(*) into v_rank from attendance where meeting_id = m.id and checked_at is not null and status in ('ontime','late') and checked_at <= a.checked_at;
      return jsonb_build_object('ok', true, 'already', true, 'name', mem.name, 'status', a.status,
        'checked_at', a.checked_at, 'late_minutes', a.late_minutes, 'rank', v_rank);
    end if;
  end if;

  if m.finalized_at is not null then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  if not m.is_special and (v_now at time zone 'Asia/Bangkok')::time < s.checkin_open_time then
    return jsonb_build_object('ok', false, 'error', 'too_early', 'open_time', to_char(s.checkin_open_time, 'HH24:MI'));
  end if;

  if s.site_lat is not null then
    if p_lat is null or p_lng is null then return jsonb_build_object('ok', false, 'error', 'no_location'); end if;
    v_dist := checkin.dist_m(s.site_lat, s.site_lng, p_lat, p_lng);
    if v_dist > s.radius_m then
      return jsonb_build_object('ok', false, 'error', 'too_far', 'distance', round(v_dist), 'radius', s.radius_m);
    end if;
  end if;

  if mem.id is null then
    if p_member_id is null then return jsonb_build_object('ok', false, 'error', 'pick_member'); end if;
    select * into mem from members where id = p_member_id and active for update;
    if mem.id is null then return jsonb_build_object('ok', false, 'error', 'pick_member'); end if;
    select * into a from attendance where meeting_id = m.id and member_id = mem.id;
    if a.id is not null and a.status in ('ontime', 'late') then
      if mem.device_id is not null and mem.device_id <> p_device then
        return jsonb_build_object('ok', false, 'error', 'bound_other', 'name', mem.name);
      end if;
      return jsonb_build_object('ok', true, 'already', true, 'name', mem.name, 'status', a.status,
        'checked_at', a.checked_at, 'late_minutes', a.late_minutes);
    end if;
    update members set device_id = p_device, device_bound_at = v_now where id = mem.id;
    if a.id is not null and a.status <> 'sub' then
      return jsonb_build_object('ok', true, 'already', true, 'name', mem.name, 'status', a.status,
        'checked_at', a.checked_at, 'late_minutes', a.late_minutes);
    end if;
  end if;

  v_cut := checkin.cutoff(m);
  if v_now > v_cut then
    v_status := 'late';
    v_late := greatest(1, ceil(extract(epoch from v_now - v_cut) / 60)::int);
  else
    v_status := 'ontime';
  end if;
  insert into attendance(meeting_id, member_id, status, checked_at, late_minutes, lat, lng, distance_m)
  values (m.id, mem.id, v_status, v_now, v_late, p_lat, p_lng, round(v_dist)::int)
  on conflict (meeting_id, member_id) do update set status = excluded.status, checked_at = excluded.checked_at, late_minutes = excluded.late_minutes, lat = excluded.lat, lng = excluded.lng, distance_m = excluded.distance_m, sub_device = null where attendance.status = 'sub';
  select * into a from attendance where meeting_id = m.id and member_id = mem.id;
  select count(*) into v_rank from attendance where meeting_id = m.id and checked_at is not null and status in ('ontime','late') and checked_at <= a.checked_at;
  return jsonb_build_object('ok', true, 'already', false, 'name', mem.name, 'status', a.status,
    'checked_at', a.checked_at, 'late_minutes', a.late_minutes, 'rank', v_rank);
end $function$;

-- ---------- settings: meeting_time + re-time meetings that have not closed yet
create or replace function public.mc_admin_save_settings(p_pass text, p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare s settings;
begin
  perform checkin.check_admin(p_pass);
  update settings set
    org_name          = coalesce(nullif(btrim(p->>'org_name'), ''), org_name),
    meeting_dow       = coalesce((p->>'meeting_dow')::int, meeting_dow),
    meeting_time      = coalesce((nullif(p->>'meeting_time', ''))::time, meeting_time),
    start_time        = coalesce((nullif(p->>'start_time', ''))::time, start_time),
    checkin_open_time = coalesce((nullif(p->>'checkin_open_time', ''))::time, checkin_open_time),
    report_time       = coalesce((nullif(p->>'report_time', ''))::time, report_time),
    star_time         = coalesce((nullif(p->>'star_time', ''))::time, star_time),
    site_lat          = case when p ? 'site_lat' then (p->>'site_lat')::double precision else site_lat end,
    site_lng          = case when p ? 'site_lng' then (p->>'site_lng')::double precision else site_lng end,
    radius_m          = greatest(20, coalesce((p->>'radius_m')::int, radius_m)),
    late_per_absence  = greatest(1, coalesce((p->>'late_per_absence')::int, late_per_absence)),
    absence_limit     = greatest(1, coalesce((p->>'absence_limit')::int, absence_limit)),
    count_from        = case when p ? 'count_from' then nullif(p->>'count_from', '')::date else count_from end,
    line_token        = coalesce(nullif(btrim(p->>'line_token'), ''), line_token),
    line_secret       = coalesce(nullif(btrim(p->>'line_secret'), ''), line_secret)
  where id = 1;
  if p ? 'group2_auto' then update settings set group2_auto = (p->>'group2_auto')::boolean where id = 1; end if;
  if coalesce((p->>'group2_clear')::boolean, false) then update settings set line_group2_id = null, group2_auto = false where id = 1; end if;
  select * into s from settings where id = 1;
  update meetings set scheduled_start = (meeting_date + s.start_time) at time zone 'Asia/Bangkok',
                      report_at = (meeting_date + s.report_time) at time zone 'Asia/Bangkok'
   where finalized_at is null and not is_special and not cancelled and opened_at is null
     and meeting_date >= (now() at time zone 'Asia/Bangkok')::date
     and (scheduled_start is distinct from (meeting_date + s.start_time) at time zone 'Asia/Bangkok'
          or report_at is distinct from (meeting_date + s.report_time) at time zone 'Asia/Bangkok');
  return jsonb_build_object('ok', true);
end $function$;

-- quick pin from the phone (only the location)
create or replace function public.mc_admin_set_pin(p_pass text, p_lat double precision, p_lng double precision, p_radius int default null)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
begin
  perform checkin.check_admin(p_pass);
  if p_lat is null or p_lng is null or abs(p_lat) > 90 or abs(p_lng) > 180 then raise exception 'ตำแหน่งไม่ถูกต้อง'; end if;
  update settings set site_lat = p_lat, site_lng = p_lng, radius_m = greatest(20, coalesce(p_radius, radius_m)) where id = 1;
  return jsonb_build_object('ok', true);
end $function$;

-- ---------- flexible meeting dates
create or replace function public.mc_admin_schedule(p_pass text, p_action text default 'list', p_date date default null)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare s settings; m meetings; today date := (now() at time zone 'Asia/Bangkok')::date; d date; out jsonb := '[]';
begin
  perform checkin.check_admin(p_pass);
  select * into s from settings where id = 1;
  if p_action <> 'list' then
    if p_date is null or p_date < today then raise exception 'เลือกวันที่ตั้งแต่วันนี้เป็นต้นไป'; end if;
    select * into m from meetings where meeting_date = p_date;
    if p_action = 'add' then
      if m.id is not null and not m.cancelled then raise exception 'วันนั้นมีรอบประชุมอยู่แล้ว'; end if;
      if m.id is not null then
        update meetings set cancelled = false, finalized_at = null, report_sent_at = null, is_special = false, opened_at = null,
          scheduled_start = (p_date + s.start_time) at time zone 'Asia/Bangkok', report_at = (p_date + s.report_time) at time zone 'Asia/Bangkok'
         where id = m.id;
      else
        insert into meetings(meeting_date, scheduled_start, report_at)
        values (p_date, (p_date + s.start_time) at time zone 'Asia/Bangkok', (p_date + s.report_time) at time zone 'Asia/Bangkok');
      end if;
    elsif p_action = 'cancel' then
      if m.id is not null and (exists (select 1 from attendance where meeting_id = m.id and status <> 'absent')
                               or exists (select 1 from visitors where meeting_id = m.id)) then
        raise exception 'รอบนี้มีคนเช็คอินแล้ว งดไม่ได้';
      end if;
      if extract(dow from p_date)::int = s.meeting_dow then
        if m.id is null then
          insert into meetings(meeting_date, cancelled, finalized_at) values (p_date, true, now());
        else
          delete from attendance where meeting_id = m.id;
          update meetings set cancelled = true, finalized_at = now(), report_at = null where id = m.id;
        end if;
      elsif m.id is not null then
        delete from meetings where id = m.id;
      end if;
    elsif p_action = 'restore' then
      if m.id is not null and m.cancelled and not exists (select 1 from attendance where meeting_id = m.id) then
        delete from meetings where id = m.id;
        if p_date = today then perform checkin.ensure_meeting(); end if;
      end if;
    else
      raise exception 'bad_action';
    end if;
  end if;
  -- next 10 weeks: regular days + any extra or cancelled rows
  for d in
    select x::date from generate_series(today, today + 70, interval '1 day') x
     where extract(dow from x)::int = s.meeting_dow
    union
    select meeting_date from meetings where meeting_date >= today and not is_special
    order by 1
  loop
    select * into m from meetings where meeting_date = d;
    out := out || jsonb_build_object('date', d, 'date_text', checkin.thai_date(d),
      'regular', extract(dow from d)::int = s.meeting_dow,
      'state', case when m.id is null then 'auto' when m.cancelled then 'cancelled' when m.finalized_at is not null then 'done' else 'scheduled' end);
  end loop;
  return jsonb_build_object('today', today, 'list', out,
    'times', jsonb_build_object('open', to_char(s.checkin_open_time, 'HH24:MI'), 'meeting', to_char(s.meeting_time, 'HH24:MI'),
      'late_after', to_char(s.start_time, 'HH24:MI'), 'close', to_char(s.report_time, 'HH24:MI')));
end $function$;

-- LINE "qr" command: next real meeting (moved / extra dates aware)
create or replace function checkin.qr_message()
 returns jsonb language plpgsql stable security definer set search_path to 'checkin', 'extensions'
as $function$
declare s settings; nowl timestamp := now() at time zone 'Asia/Bangkok'; d date; delta int; m meetings; x date;
begin
  select * into s from settings where id = 1;
  delta := (s.meeting_dow - extract(dow from nowl)::int + 7) % 7;
  if delta = 0 and nowl::time >= s.report_time then delta := 7; end if;
  d := nowl::date + delta;
  select meeting_date into x from meetings
   where not is_special and not cancelled and finalized_at is null
     and meeting_date >= nowl::date and meeting_date < d
     and (meeting_date > nowl::date or nowl::time < s.report_time)
   order by meeting_date limit 1;
  if x is not null then return checkin.checkin_card_for_date(x); end if;
  select * into m from meetings where meeting_date = d and not is_special;
  if m.id is not null and m.cancelled then
    select meeting_date into x from meetings
     where not is_special and not cancelled and finalized_at is null and meeting_date > d and meeting_date < d + 7
     order by meeting_date limit 1;
    if x is not null then return checkin.checkin_card_for_date(x); end if;
    return jsonb_build_object('type', 'text', 'text', '🚫 งดประชุมวัน' || checkin.thai_date(d));
  end if;
  return checkin.checkin_card_for_date(d);
end $function$;

-- dashboard: expose meeting_time
do $$ declare src text; begin
  src := pg_get_functiondef('public.mc_admin_dashboard(text,bigint)'::regprocedure);
  if position('meeting_time' in src) = 0 then
    src := replace(src, '''start_time'', to_char(s.start_time, ''HH24:MI''),',
                        '''start_time'', to_char(s.start_time, ''HH24:MI''), ''meeting_time'', to_char(s.meeting_time, ''HH24:MI''),');
    execute src;
  end if;
end $$;

grant execute on function public.mc_admin_log(text, int), public.mc_admin_set_pin(text, double precision, double precision, int),
  public.mc_admin_schedule(text, text, date) to anon, authenticated;
