create or replace function public.get_customer_gift_cards(p_token uuid)
returns table (
  code text,
  gift_type text,
  amount bigint,
  service_name text,
  expires_at timestamptz,
  note text,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $function$
  select g.code, g.gift_type, g.amount, g.service_name, g.expires_at, g.note, g.created_at
  from public.gift_cards g
  join public.customers c on c.id = g.customer_id
  join public.shops s on s.id = g.shop_id
  where c.card_token = p_token
    and s.is_active = true
    and g.status = 'active'
    and (g.expires_at is null or g.expires_at > now())
  order by g.created_at desc
  limit 20;
$function$;

revoke all on function public.get_customer_gift_cards(uuid) from public, anon, authenticated;
grant execute on function public.get_customer_gift_cards(uuid) to anon, authenticated;

notify pgrst, 'reload schema';
