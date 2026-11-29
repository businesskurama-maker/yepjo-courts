-- Walk-in bookings with a discount voucher.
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
declare a uuid := gen_random_uuid(); adm uuid := gen_random_uuid(); c1 int; c2 int; w uuid; v text;
begin
  select id into c1 from courts where sport = 'pickleball' and name = 'Court 1';
  select id into c2 from courts where sport = 'pickleball' and name = 'Court 2';
  insert into auth.users (id, email, raw_user_meta_data) values (a, 'ana@example.com', '{}'), (adm, 'owner@example.com', '{}');
  perform t.run(a, $q$select (save_profile('Ana Cruz', '09171234567')).phone$q$);
  perform t.run(adm, $q$select (save_profile('Staff Mia', '09191234567')).phone$q$);
  insert into admins (user_id) values (adm);
  perform t.run(adm, $q$select code from admin_create_vouchers('percent', 20, 1, 'Partner', 1, null, 'PARTNER20')$q$);
  perform t.run(adm, $q$select code from admin_create_vouchers('amount', 1000, 1, 'VIP', null, null, 'VIP1000')$q$);

  perform t.run(a, format($q$select admin_check_voucher('PARTNER20', %s, %s, %s)$q$, c1, t.slot(2, '10:00'), t.slot(2, '12:00')), 'FORBIDDEN');
  perform t.eq(t.run(adm, format($q$select (x->>'price') || '/' || (x->>'discount') || '/' || (x->>'total') from admin_check_voucher(' partner20 ', %s, %s, %s) x$q$, c1, t.slot(2, '10:00'), t.slot(2, '12:00'))),
               '600.00/120.00/480.00', 'staff preview the discount');
  perform t.run(adm, format($q$select admin_check_voucher('NOPE', %s, %s, %s)$q$, c1, t.slot(2, '10:00'), t.slot(2, '12:00')), 'VOUCHER_INVALID');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s, %s], %s, %s, 'walk_in', 'Juan', null, null, 'cash', 'PARTNER20')$q$, c1, c2, t.slot(2, '10:00'), t.slot(2, '12:00')), 'one court at a time');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'block', null, null, 'Repair', null, 'PARTNER20')$q$, c1, t.slot(2, '10:00'), t.slot(2, '12:00')), 'VOUCHER_INVALID');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'walk_in', 'Juan', null, null, 'cash', 'NOPE')$q$, c1, t.slot(2, '10:00'), t.slot(2, '12:00')), 'VOUCHER_INVALID');
  perform t.eq((select count(*)::text from reservations), '0', 'a bad code saves nothing');

  w := t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'walk_in', 'Juan Cruz', null, null, 'cash', 'partner20')$q$, c1, t.slot(2, '10:00'), t.slot(2, '12:00')))::uuid;
  perform t.eq((select amount || '/' || discount || '/' || voucher_code || '/' || paid_amount || '/' || payment_status from reservations where id = w),
               '480.00/120.00/PARTNER20/480.00/verified', 'paid walk-in with 20% off');
  perform t.eq((select details->>'label' from activity_logs where action = 'voucher.use' and entity_id = w::text),
               (select reference from reservations where id = w) || ' · Juan Cruz · voucher PARTNER20 · 120.00 off · entered by Staff Mia', 'voucher use logged');
  perform t.eq((select details->>'amount' from activity_logs where action = 'payment.received' and entity_id = w::text), '480.00', 'payment logged at the discounted amount');
  perform t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'walk_in', 'Lia', null, null, 'cash', 'PARTNER20')$q$, c2, t.slot(2, '10:00'), t.slot(2, '11:00')), 'already been used');
  perform t.eq(t.run(adm, $q$select uses from admin_vouchers() where code = 'PARTNER20'$q$), '1', 'voucher list counts the walk-in use');

  w := t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'walk_in', 'Lia', null, null, null, 'VIP1000')$q$, c2, t.slot(2, '10:00'), t.slot(2, '11:00')))::uuid;
  perform t.eq((select amount || '/' || discount from reservations where id = w), '0.00/300.00', 'discount never goes below zero; unpaid walk-in');
  perform t.eq(t.run(adm, 'select count(*) from admin_payments_due(4)'), '0', 'a fully discounted walk-in has nothing to collect');
  w := t.run(adm, format($q$select id from admin_create_reservations(array[%s], %s, %s, 'walk_in', 'Paolo', null, null)$q$, c2, t.slot(2, '14:00'), t.slot(2, '15:00')))::uuid;
  perform t.eq((select amount || '/' || discount || '/' || coalesce(voucher_code, 'none') from reservations where id = w), '300.00/0.00/none', 'walk-in without a voucher is unchanged');
  raise notice '=== WALK-IN VOUCHER CHECKS PASSED ===';
end $$;
rollback;
