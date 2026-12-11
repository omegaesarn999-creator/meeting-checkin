-- 2026-12-11: self sign-up for admins, owner approves (migration checkin_admin_requests)
create table if not exists checkin.admin_requests (
  id bigserial primary key,
  username text not null,
  pass_hash text not null,
  full_name text not null,
  phone text,
  note text,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by text
);
create unique index if not exists admin_requests_pending_user on checkin.admin_requests(username) where status = 'pending';
alter table checkin.admin_requests enable row level security;

drop trigger if exists zz_admin_log on checkin.admin_requests;
create trigger zz_admin_log after insert or update or delete on checkin.admin_requests for each row execute function checkin.log_change();

-- anyone with the link can ask; nothing is granted until the owner approves
create or replace function public.mc_admin_request(p_user text, p_password text, p_name text, p_phone text default null, p_note text default null)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare u text := lower(btrim(coalesce(p_user, '')));
begin
  if u !~ '^[a-z0-9._-]{3,30}$' then raise exception 'ชื่อผู้ใช้ต้องเป็น a-z, 0-9 ยาว 3-30 ตัว'; end if;
  if length(coalesce(p_password, '')) < 8 then raise exception 'รหัสผ่านต้องยาวอย่างน้อย 8 ตัวอักษร'; end if;
  if length(btrim(coalesce(p_name, ''))) < 2 then raise exception 'กรุณาใส่ชื่อ-นามสกุล'; end if;
  if exists (select 1 from admins where username = u) then raise exception 'มีชื่อผู้ใช้นี้อยู่แล้ว'; end if;
  if exists (select 1 from admin_requests where username = u and status = 'pending') then raise exception 'ชื่อผู้ใช้นี้ส่งคำขอไว้แล้ว รอผู้ดูแลหลักอนุมัติ'; end if;
  if (select count(*) from admin_requests where status = 'pending') >= 20 then raise exception 'มีคำขอรออนุมัติมากเกินไป กรุณาติดต่อผู้ดูแลหลัก'; end if;
  if (select count(*) from admin_requests where created_at > now() - interval '1 hour') >= 10 then
    perform pg_sleep(1); raise exception 'มีการสมัครถี่เกินไป กรุณาลองใหม่ภายหลัง';
  end if;
  insert into admin_requests(username, pass_hash, full_name, phone, note)
  values (u, crypt(p_password, gen_salt('bf', 10)), left(btrim(p_name), 100), left(nullif(btrim(coalesce(p_phone, '')), ''), 30), left(nullif(btrim(coalesce(p_note, '')), ''), 300));
  return jsonb_build_object('ok', true);
end $function$;

create or replace function public.mc_admin_review_request(p_pass text, p_id bigint, p_approve boolean)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare o admins; r admin_requests;
begin
  o := checkin.check_owner(p_pass);
  select * into r from admin_requests where id = p_id and status = 'pending' for update;
  if r.id is null then raise exception 'ไม่พบคำขอ หรือดำเนินการไปแล้ว'; end if;
  if p_approve then
    if exists (select 1 from admins where username = r.username) then raise exception 'มีชื่อผู้ใช้นี้อยู่แล้ว'; end if;
    insert into admins(username, pass_hash, is_owner) values (r.username, r.pass_hash, false);
  end if;
  update admin_requests set status = case when p_approve then 'approved' else 'rejected' end,
    reviewed_at = now(), reviewed_by = o.username where id = r.id;
  return jsonb_build_object('ok', true);
end $function$;

create or replace function public.mc_admin_list_admins(p_pass text)
 returns jsonb language plpgsql security definer set search_path to 'checkin', 'extensions'
as $function$
declare a admins;
begin
  a := checkin.check_admin(p_pass);
  return jsonb_build_object('me', jsonb_build_object('id', a.id, 'username', a.username, 'is_owner', a.is_owner),
    'admins', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'username', username, 'is_owner', is_owner, 'created_at', created_at)
                 order by is_owner desc, username), '[]'::jsonb) from admins),
    'requests', case when a.is_owner then (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'username', username, 'full_name', full_name,
                 'phone', phone, 'note', note, 'created_at', created_at) order by created_at), '[]'::jsonb)
                 from admin_requests where status = 'pending') else '[]'::jsonb end);
end $function$;

grant execute on function public.mc_admin_request(text, text, text, text, text), public.mc_admin_review_request(text, bigint, boolean) to anon, authenticated;
