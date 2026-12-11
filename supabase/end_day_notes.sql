-- 2026-12-11: notes on attendance (e.g. reason for leave), "จบวัน" lock (migration checkin_end_day_notes)
alter table checkin.attendance add column if not exists note text;
alter table checkin.meetings add column if not exists ended_at timestamptz;
alter table checkin.meetings add column if not exists ended_by text;

-- edits are refused once the day is ended (unlock first)
do $$ declare f text; src text; guard text := $g$if m.id is null then raise exception 'ไม่พบรอบประชุม'; end if;
  if m.ended_at is not null then raise exception 'รอบนี้กด “จบวัน” แล้ว — กดปลดล็อกในหน้าประวัติก่อนแก้ไข'; end if;$g$;
begin
  foreach f in array array['public.mc_admin_set_attendance(text,bigint,bigint,text)', 'public.mc_admin_set_checkin_time(text,bigint,bigint,text)'] loop
    src := pg_get_functiondef(f::regprocedure);
    if position('ended_at' in src) = 0 then
      src := replace(src, $r$if m.id is null then raise exception 'ไม่พบรอบประชุม'; end if;$r$, guard);
      if position('ended_at' in src) = 0 then raise exception 'guard not inserted in %', f; end if;
      execute src;
    end if;
  end loop;
end $$;

create or replace function public.mc_admin_set_note(p_pass text, p_meeting_id bigint, p_member_id bigint, p_note text)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare m meetings;
begin
  perform checkin.check_admin(p_pass);
  select * into m from meetings where id = p_meeting_id;
  if m.id is null then raise exception 'ไม่พบรอบประชุม'; end if;
  if m.ended_at is not null then raise exception 'รอบนี้กด “จบวัน” แล้ว — กดปลดล็อกในหน้าประวัติก่อนแก้ไข'; end if;
  update attendance set note = left(nullif(btrim(coalesce(p_note, '')), ''), 200), edited_at = now()
   where meeting_id = p_meeting_id and member_id = p_member_id;
  if not found then raise exception 'ยังไม่มีรายการของคนนี้ในรอบนี้'; end if;
  return jsonb_build_object('ok', true);
end $function$;

create or replace function public.mc_admin_end_day(p_pass text, p_meeting_id bigint, p_unlock boolean default false)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare a admins; m meetings;
begin
  a := checkin.check_admin(p_pass);
  select * into m from meetings where id = p_meeting_id for update;
  if m.id is null then raise exception 'ไม่พบรอบประชุม'; end if;
  if coalesce(p_unlock, false) then
    update meetings set ended_at = null, ended_by = null where id = m.id;
  else
    if m.finalized_at is null then
      perform checkin.finalize(m.id);
      update meetings set report_sent_at = coalesce(report_sent_at, now()) where id = m.id;
    end if;
    update members set device_id = null, device_bound_at = null where device_id is not null;
    update meetings set ended_at = now(), ended_by = a.username where id = m.id;
  end if;
  return jsonb_build_object('ok', true);
end $function$;

grant execute on function public.mc_admin_set_note(text, bigint, bigint, text), public.mc_admin_end_day(text, bigint, boolean) to anon, authenticated;

-- dashboard: ended_at / ended_by and the note per row
do $$ declare src text; begin
  src := pg_get_functiondef('public.mc_admin_dashboard(text,bigint)'::regprocedure);
  if position('ended_at' in src) = 0 then
    src := replace(src, $r$'report_sent_at', m.report_sent_at)$r$, $r$'report_sent_at', m.report_sent_at, 'ended_at', m.ended_at, 'ended_by', m.ended_by)$r$);
    src := replace(src, $r$'edited', a.edited_at is not null)$r$, $r$'edited', a.edited_at is not null, 'note', a.note)$r$);
    if position('ended_at' in src) = 0 or position('a.note' in src) = 0 then raise exception 'dashboard patch failed'; end if;
    execute src;
  end if;
end $$;

-- LINE reports / commands: show the note after the name of people on leave
do $$ declare f text; src text; n text;
begin
  foreach f in array array['checkin.report_flex(bigint)', 'checkin.report_text(bigint)', 'checkin.report2_flex(bigint)', 'checkin.report2_text(bigint)', 'checkin.line_command(text)'] loop
    src := pg_get_functiondef(f::regprocedure);
    n := regexp_replace(src,
      $r$select mb\.name(\s*,\s*st\.excused)?\s+from attendance a join members mb on mb\.id = a\.member_id(?=(\s+join checkin\.stats\(\) st on st\.id = mb\.id)?\s+where a\.meeting_id = (p_meeting|m\.id) and a\.status = 'excused')$r$,
      $r$select mb.name || coalesce(' (' || a.note || ')', '') as name\1 from attendance a join members mb on mb.id = a.member_id$r$, 'g');
    if n <> src then execute n; raise notice 'patched %', f; else raise notice 'unchanged %', f; end if;
  end loop;
end $$;

-- 2026-12-11 later (migration checkin_end_day_owner_unlock): unlocking (p_unlock = true) is owner-only: 'if not a.is_owner then raise exception ''ปลดล็อกได้เฉพาะผู้ดูแลหลักเท่านั้น'''
