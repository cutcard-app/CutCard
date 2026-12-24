alter table public.customers
  add column if not exists booking_cooldown_until timestamptz;

create or replace function public.cancel_customer_appointment(p_token uuid, p_appointment_id uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_customer_id uuid;
begin
  select c.id into v_customer_id
  from public.customers c
  where c.card_token = p_token;

  if v_customer_id is null then
    raise exception 'invalid_customer_card';
  end if;

  perform pg_advisory_xact_lock(hashtext(v_customer_id::text), hashtext('cutcard_customer_booking'));

  update public.appointments a
  set status = 'cancelled', updated_at = now()
  where a.id = p_appointment_id
    and a.customer_id = v_customer_id
    and a.status = 'pending'
    and a.starts_at > now();

  if not found then
    raise exception 'appointment_cannot_be_cancelled';
  end if;

  update public.customers
  set booking_cooldown_until = now() + interval '2 minutes'
  where id = v_customer_id;
end;
$function$;

create or replace function public.create_customer_appointment_request(
  p_token uuid,
  p_start timestamp with time zone,
  p_duration integer,
  p_service text,
  p_customer_note text default null
)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_customer_id uuid;
  v_shop_id uuid;
  v_id uuid;
  v_day date;
  v_cooldown_until timestamptz;
begin
  select c.id, c.shop_id, c.booking_cooldown_until
  into v_customer_id, v_shop_id, v_cooldown_until
  from public.customers c
  join public.shops s on s.id = c.shop_id
  where c.card_token = p_token
    and s.is_active
    and (s.expires_at is null or s.expires_at > now());

  if v_customer_id is null then raise exception 'invalid_customer_card'; end if;
  if p_duration not between 15 and 240 then raise exception 'invalid_duration'; end if;
  if length(trim(coalesce(p_service, ''))) < 1 or length(p_service) > 80 then raise exception 'invalid_service'; end if;
  if length(coalesce(p_customer_note, '')) > 1000 then raise exception 'note_too_long'; end if;

  perform pg_advisory_xact_lock(hashtext(v_customer_id::text), hashtext('cutcard_customer_booking'));

  select c.booking_cooldown_until into v_cooldown_until
  from public.customers c where c.id = v_customer_id;

  if v_cooldown_until is not null and v_cooldown_until > now() then
    raise exception 'customer_booking_cooldown';
  end if;

  if exists (
    select 1 from public.appointments a
    where a.customer_id = v_customer_id
      and a.status in ('pending', 'confirmed')
      and a.starts_at > now()
  ) then raise exception 'customer_has_active_appointment'; end if;

  v_day := (p_start at time zone coalesce(
    (select timezone from public.appointment_settings where shop_id = v_shop_id), 'UTC'
  ))::date;

  perform pg_advisory_xact_lock(hashtext(v_shop_id::text), hashtext(v_day::text));

  if not public._cutcard_appointment_slot_valid(v_shop_id, p_start, p_duration) then
    raise exception 'slot_not_available';
  end if;

  if exists (
    select 1 from public.appointments a where a.shop_id = v_shop_id
      and a.status = 'confirmed'
      and a.starts_at < p_start + make_interval(mins => p_duration)
      and a.ends_at > p_start
  ) then raise exception 'slot_not_available'; end if;

  insert into public.appointments(
    shop_id, customer_id, service_name, duration_minutes,
    starts_at, ends_at, customer_note, status, booking_source
  ) values (
    v_shop_id, v_customer_id, trim(p_service), p_duration,
    p_start, p_start + make_interval(mins => p_duration),
    nullif(trim(coalesce(p_customer_note, '')), ''), 'pending', 'customer'
  ) returning id into v_id;

  return v_id;
end;
$function$;