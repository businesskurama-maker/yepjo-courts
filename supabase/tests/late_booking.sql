-- Booking a time slot shortly after it has started.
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
declare a uuid := gen_random_uuid(); c1 int; c2 int; r uuid;
  h timestamptz := date_trunc('hour', now());   -- the slot that is running now
begin
  select id into c1 from courts where sport = 'pickleball' and name = 'Court 1';
  select id into c2 from courts where sport = 'pickleball' and name = 'Court 2';
  insert into auth.users (id, email, raw_user_meta_data) values (a, 'ana@example.com', '{}');
  perform t.run(a, $q$select (save_profile('Ana Cruz', '09171234567')).phone$q$);
  update court_hours set opens = '00:00', closes = '00:00';     -- open all day so the test works at any hour
  perform t.eq((select late_booking_minutes::text from settings), '20', 'default is 20 minutes');

  update settings set late_booking_minutes = 59 - 4 where id;   -- 55: the running slot is inside the window unless the hour is nearly over
  if now() - h < interval '54 minutes' then
    r := t.run(a, format('select (book_court(%s, %L, 60)).id', c1, h))::uuid;
    perform t.eq((select status || '/' || amount from reservations where id = r), 'confirmed/300.00', 'a slot that already started can be booked, full price');
  end if;
  update settings set late_booking_minutes = 0 where id;
  perform t.run(a, format('select (book_court(%s, %L, 60)).id', c2, h), 'PAST_TIME');
  update settings set late_booking_minutes = 20 where id;
  perform t.run(a, format('select (book_court(%s, %L, 60)).id', c2, h - interval '1 hour'), 'PAST_TIME');
  if now() - h > interval '21 minutes' then
    perform t.run(a, format('select (book_court(%s, %L, 60)).id', c2, h), 'PAST_TIME');
  else
    perform t.run(a, format('select (book_court(%s, %L, 60)).id', c2, h));
  end if;
  perform t.run(a, 'update settings set late_booking_minutes = 0 where id returning id');
  begin update settings set late_booking_minutes = 90 where id; perform t.eq('saved', 'refused', 'more than 55 minutes is refused');
  exception when check_violation then perform t.eq('refused', 'refused', 'more than 55 minutes is refused'); end;
  raise notice '=== LATE BOOKING CHECKS PASSED ===';
end $$;
rollback;
