-- Recording a walk-in after it was played.
\set ON_ERROR_STOP 1
begin;
update public.court_hours set opens = '07:00', closes = '01:00', is_closed = false;
delete from public.closures; delete from public.court_rates; update public.courts set hourly_rate = 300;
update public.settings set max_active_bookings = 50, online_payment_enabled = true, payment_qr_path = 'payments/qr.webp', allow_pay_at_venue = true,
  cancel_cutoff_hours = 6, cancel_fee_percent = 50, cafe_opens = '00:00', cafe_closes = '00:00', cafe_prep_minutes = 15,
  points_purchase_amount = 200, rewards_enabled = true where id;
create schema t;

-- Runs p_sql as the given user (NULL = signed-out guest) with RLS in force.
create function t.run(p_uid uuid, p_sql text, p_expect text default null) returns text
language plpgsql as $$
declare v_err text := null; v_res text;
begin
  perform set_config('request.jwt.claims',
    case when p_uid is null then '' else json_build_object('sub', p_uid, 'role', 'authenticated')::text end, true);
  perform set_config('role', case when p_uid is null then 'anon' else 'authenticated' end, true);
  begin
    execute p_sql into v_res;
  exception when others then v_err := sqlerrm;
  end;
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims', '', true);
  if p_expect is null and v_err is not null then
    raise exception 'UNEXPECTED ERROR [%]: %', p_sql, v_err;
  end if;
  if p_expect is not null and (v_err is null or v_err not like '%' || p_expect || '%') then
    raise exception 'EXPECTED "%" but got "%" [%]', p_expect, coalesce(v_err, 'success → ' || coalesce(v_res, 'null')), p_sql;
  end if;
  raise notice 'ok  %  %', rpad(coalesce(p_expect, 'success'), 20), left(regexp_replace(p_sql, '\s+', ' ', 'g'), 95);
  return v_res;
end $$;

create function t.eq(p_got text, p_want text, p_label text) returns void language plpgsql as $$
begin
  if p_got is distinct from p_want then raise exception 'FAILED %: got "%", wanted "%"', p_label, p_got, p_want; end if;
  raise notice 'ok  %  %', rpad('= ' || coalesce(p_want, 'null'), 20), p_label;
end $$;

-- Manila wall-clock time N days from today, as a quoted timestamptz literal.
create function t.slot(p_days int, p_time time) returns text language sql as $$
  select quote_literal((((now() at time zone 'Asia/Manila')::date + p_days + p_time) at time zone 'Asia/Manila')::text)
$$;

do $$
declare adm uuid := gen_random_uuid(); c1 int; w uuid; v text; d date := ((now() - interval '2 days') at time zone 'Asia/Manila')::date;
  s timestamptz; e timestamptz;
begin
  select id into c1 from courts where sport = 'pickleball' and name = 'Court 1';
  insert into auth.users (id, email, raw_user_meta_data) values (adm, 'owner@example.com', '{}');
  perform t.run(adm, $q$select (save_profile('Staff Mia', '09191234567')).phone$q$);
  insert into admins (user_id) values (adm);
  s := (d::text || ' 10:00')::timestamp at time zone 'Asia/Manila'; e := s + interval '2 hours';

  w := t.run(adm, format($q$select id from admin_create_reservations(array[%s], %L, %L, 'walk_in', 'Forgotten Fred', null, null, 'cash')$q$, c1, s, e))::uuid;
  perform t.eq((select amount || '/' || payment_status || '/' || paid_via from reservations where id = w), '600.00/verified/cash', 'past walk-in saved as paid');
  perform t.eq((select (details->>'recorded_late') || ' | ' || ((details->>'label') like 'Forgotten Fred · Court 1 · played % · recorded late by Staff Mia') from activity_logs where action = 'reservation.walk_in' and entity_id = w::text), 'true | true', 'log marks it as recorded late');
  v := t.run(adm, format($q$select (admin_sales_report(%L)->'totals'->>'revenue') || '/' || (select count(*) from jsonb_array_elements(admin_sales_report(%L)->'rows') x where x->>'customer' = 'Forgotten Fred' and x->>'date' = %L)$q$, date_trunc('month', d)::date, date_trunc('month', d)::date, d));
  perform t.eq(v, '600.00/1', 'counted in the sales report on the day it was played');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s], %L, %L, 'walk_in', 'Double', null, null, 'cash')$q$, c1, s, e), 'SLOT_TAKEN');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s], %L, %L, 'block', null, null, 'Old repair')$q$, c1, s + interval '5 hours', e + interval '5 hours'), 'PAST_TIME');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s], %L, %L, 'walk_in', 'Ancient', null, null, 'cash')$q$, c1, s - interval '120 days', e - interval '120 days'), 'PAST_TIME');
  w := t.run(adm, format($q$select id from admin_create_reservations(array[%s], %L, %L, 'walk_in', 'Owes Olga', null, null)$q$, c1, s + interval '3 hours', e + interval '3 hours'))::uuid;
  perform t.eq(t.run(adm, 'select sum(due) from admin_payments_due()'), '600.00', 'late walk-in not paid yet is on the to-collect list');
  w := t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'walk_in', 'Future Fe', null, null, 'cash')$q$, c1, t.slot(2, '10:00'), t.slot(2, '11:00')))::uuid;
  perform t.eq((select details->>'recorded_late' from activity_logs where action = 'reservation.walk_in' and entity_id = w::text), 'false', 'a normal walk-in is not marked late');
  raise notice '=== LATE WALK-IN CHECKS PASSED ===';
end $$;
rollback;
