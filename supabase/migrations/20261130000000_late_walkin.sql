-- A walk-in that staff forgot to record can be added after it was played (up to 90 days back).
-- It is counted in the sales report on the day it was played, and the activity log marks it as recorded late.
create or replace function public.admin_create_reservations(
  p_court_ids int[], p_starts_at timestamptz, p_ends_at timestamptz, p_kind text,
  p_customer_name text default null, p_customer_phone text default null, p_note text default null,
  p_paid_via text default null, p_voucher text default null)
returns setof public.reservations language plpgsql security definer set search_path = public, extensions as $$
declare
  v_court public.courts; v_id int; v_row public.reservations; v_try int; v_amt numeric;
  v_name text := nullif(trim(coalesce(p_customer_name, '')), '');
  v_paid boolean := p_kind = 'walk_in' and p_paid_via is not null;
  v_who text := public._staff_name();
  v_code text := nullif(upper(regexp_replace(coalesce(p_voucher, ''), '\s', '', 'g')), '');
  v public.vouchers; v_disc numeric := 0; v_late boolean := false;
begin
  if not public.is_admin() then raise exception 'FORBIDDEN: Administrator access is required.'; end if;
  if p_kind not in ('walk_in', 'block') then raise exception 'INVALID_REQUEST: Unknown reservation type.'; end if;
  if p_paid_via is not null and p_paid_via not in ('cash', 'gcash', 'maya', 'bank', 'other') then
    raise exception 'INVALID_REQUEST: Choose how the customer paid.';
  end if;
  if p_court_ids is null or cardinality(p_court_ids) = 0 then raise exception 'INVALID_REQUEST: Choose at least one court.'; end if;
  if p_starts_at is null or p_ends_at is null or p_ends_at <= p_starts_at then
    raise exception 'INVALID_REQUEST: The end must be after the start.';
  end if;
  -- a walk-in that staff forgot to record can be added afterwards (up to 90 days back); a block cannot
  if p_ends_at <= now() then
    if p_kind <> 'walk_in' then raise exception 'PAST_TIME: That period has already ended.'; end if;
    if p_starts_at < now() - interval '90 days' then
      raise exception 'PAST_TIME: A walk-in can be recorded up to 90 days back.';
    end if;
    v_late := true;
  end if;
  if p_kind = 'walk_in' and p_ends_at - p_starts_at > interval '24 hours' then
    raise exception 'INVALID_DURATION: A walk-in booking cannot be longer than 24 hours.';
  end if;
  if p_kind = 'block' and p_ends_at - p_starts_at > interval '62 days' then
    raise exception 'INVALID_DURATION: A block cannot be longer than 62 days.';
  end if;
  if p_kind = 'walk_in' and v_name is null then
    raise exception 'INVALID_REQUEST: Enter the customer''s name for a walk-in.';
  end if;

  if v_code is not null then
    if p_kind <> 'walk_in' then raise exception 'VOUCHER_INVALID: A voucher can only be used on a walk-in booking.'; end if;
    if cardinality(p_court_ids) <> 1 then raise exception 'VOUCHER_INVALID: Use a voucher on one court at a time.'; end if;
    v := public._voucher_for(v_code, null);
  end if;

  foreach v_id in array p_court_ids loop
    select * into v_court from public.courts where id = v_id;
    if not found then raise exception 'COURT_UNAVAILABLE: Court not found.'; end if;
    perform public._expire_payment_holds(v_id, p_starts_at, p_ends_at);
    v_amt := case when p_kind = 'walk_in' then public._price(v_id, p_starts_at, p_ends_at) end;
    if v_code is not null then
      if v_amt is null then raise exception 'VOUCHER_INVALID: This court has no set price, so a voucher cannot be used.'; end if;
      v_disc := public._voucher_discount(v, v_amt);
      v_amt := v_amt - v_disc;
    end if;
    v_try := 0;
    loop
      v_try := v_try + 1;
      begin
        insert into public.reservations
          (reference, court_id, kind, starts_at, ends_at, customer_name, customer_phone, note, amount, created_by,
           payment_status, payment_verified_at, payment_verified_by, paid_via, paid_amount, paid_by_name, voucher_code, discount)
        values
          (public._new_reference(), v_id, p_kind, p_starts_at, p_ends_at, v_name,
           nullif(trim(coalesce(p_customer_phone, '')), ''), nullif(trim(coalesce(p_note, '')), ''), v_amt, auth.uid(),
           case when v_paid then 'verified' else 'not_required' end,
           case when v_paid then now() end, case when v_paid then auth.uid() end,
           case when v_paid then p_paid_via end, case when v_paid then coalesce(v_amt, 0) end,
           case when v_paid then v_who end, v_code, v_disc)
        returning * into v_row;
        exit;
      exception
        when exclusion_violation then
          raise exception 'SLOT_TAKEN: % already has a booking, payment hold or block in that period. Nothing was saved.', v_court.name;
        when unique_violation then
          if v_try >= 5 then raise; end if;
      end;
    end loop;
    perform public._log('reservation.' || p_kind, 'reservations', v_row.id::text,
      jsonb_build_object('reference', v_row.reference, 'court', v_court.name,
                         'starts_at', p_starts_at, 'ends_at', p_ends_at, 'recorded_late', v_late, 'by', v_who,
                         'label', coalesce(v_name, p_note) || case when v_late then ' · ' || v_court.name || ' · played '
                                    || to_char(p_starts_at at time zone 'Asia/Manila', 'Mon DD, HH12:MI AM') || ' · recorded late by ' || coalesce(v_who, 'staff') else '' end));
    if v_code is not null then
      -- the price rules on insert set the full price; put the discounted amount back
      update public.reservations set amount = v_amt, discount = v_disc, voucher_code = v_code where id = v_row.id returning * into v_row;
      perform public._log('voucher.use', 'reservation', v_row.id::text,
        jsonb_build_object('reference', v_row.reference, 'code', v_code, 'discount', v_disc, 'walk_in', true, 'by', v_who,
                           'label', v_row.reference || ' · ' || v_name || ' · voucher ' || v_code || ' · '
                                    || to_char(v_disc, 'FM999,999,990.00') || ' off · entered by ' || coalesce(v_who, 'staff')));
    end if;
    if v_paid then
      perform public._log('payment.received', 'reservations', v_row.id::text,
        jsonb_build_object('reference', v_row.reference, 'court', v_court.name, 'customer', v_name,
                           'amount', coalesce(v_amt, 0), 'expected', coalesce(v_amt, 0), 'via', p_paid_via,
                           'received_by', v_who, 'from_block', false,
                           'label', v_row.reference || ' · ' || v_name || ' · '
                                    || to_char(coalesce(v_amt, 0), 'FM999,999,990.00') || ' ' || public._via_label(p_paid_via)
                                    || ' · received by ' || coalesce(v_who, 'staff')));
    end if;
    return next v_row;
  end loop;
end $$;
