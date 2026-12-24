-- CUTCARD: public shop profiles and customer missions
alter table public.shops
  add column if not exists public_description text not null default '',
  add column if not exists public_address text not null default '',
  add column if not exists public_phone text not null default '',
  add column if not exists public_instagram text not null default '',
  add column if not exists public_services text not null default '',
  add column if not exists public_logo_url text not null default '';

create table if not exists public.shop_missions (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  title text not null,
  description text not null default '',
  mission_type text not null check (mission_type in ('visits','stamps','referrals')),
  target integer not null check (target between 1 and 10000),
  reward_title text not null,
  is_active boolean not null default true,
  starts_at timestamptz,
  ends_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint shop_missions_title_len check (char_length(title) between 2 and 80),
  constraint shop_missions_reward_len check (char_length(reward_title) between 2 and 120),
  constraint shop_missions_date_order check (ends_at is null or starts_at is null or ends_at > starts_at)
);
create index if not exists shop_missions_shop_active_idx on public.shop_missions(shop_id,is_active,created_at desc);
alter table public.shop_missions enable row level security;
revoke all on table public.shop_missions from public, anon, authenticated;

drop function if exists public.update_shop_public_profile(uuid,text,text,text,text,text);

create function public.update_shop_public_profile(
  p_shop_id uuid,p_description text,p_address text,p_phone text,p_instagram text,p_services text,p_logo_url text
) returns void language plpgsql security definer set search_path to ''
as $
declare v_logo text := nullif(btrim(coalesce(p_logo_url,'')),''); v_phone text := btrim(coalesce(p_phone,''));
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=auth.uid()
  )) then raise exception 'shop_access_denied'; end if;
  if char_length(coalesce(p_description,'')) > 500 then raise exception 'description_too_long'; end if;
  if char_length(coalesce(p_address,'')) > 180 then raise exception 'address_too_long'; end if;
  if char_length(v_phone) > 40 then raise exception 'phone_too_long'; end if;
  if char_length(coalesce(p_instagram,'')) > 80 then raise exception 'instagram_too_long'; end if;
  if char_length(coalesce(p_services,'')) > 800 then raise exception 'services_too_long'; end if;
  if v_logo is not null and (char_length(v_logo)>500 or v_logo !~* '^https?://') then raise exception 'invalid_logo_url'; end if;
  update public.shops set public_description=btrim(coalesce(p_description,'')),public_address=btrim(coalesce(p_address,'')),public_phone=v_phone,
    public_instagram=btrim(coalesce(p_instagram,'')),public_services=btrim(coalesce(p_services,'')),public_logo_url=coalesce(v_logo,'')
  where id=p_shop_id;
  if not found then raise exception 'shop_not_found'; end if;
end;
$$;
revoke all on function public.update_shop_public_profile(uuid,text,text,text,text,text,text) from public, anon, authenticated;
grant execute on function public.update_shop_public_profile(uuid,text,text,text,text,text,text) to authenticated;

create or replace function public.list_shop_missions(p_shop_id uuid)
returns jsonb language plpgsql stable security definer set search_path to ''
as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=auth.uid()
  )) then raise exception 'shop_access_denied'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id',m.id,'title',m.title,'description',m.description,'mission_type',m.mission_type,'target',m.target,
    'reward_title',m.reward_title,'is_active',m.is_active,'starts_at',m.starts_at,'ends_at',m.ends_at,'created_at',m.created_at
  ) order by m.created_at desc) from public.shop_missions m where m.shop_id=p_shop_id),'[]'::jsonb);
end;
$$;
revoke all on function public.list_shop_missions(uuid) from public, anon, authenticated;
grant execute on function public.list_shop_missions(uuid) to authenticated;

create or replace function public.save_shop_mission(
  p_mission_id uuid,p_shop_id uuid,p_title text,p_description text,p_mission_type text,p_target integer,
  p_reward_title text,p_is_active boolean,p_starts_at timestamptz,p_ends_at timestamptz
) returns uuid language plpgsql security definer set search_path to ''
as $$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=auth.uid()
  )) then raise exception 'shop_access_denied'; end if;
  if p_mission_type not in ('visits','stamps','referrals') then raise exception 'invalid_mission_type'; end if;
  if p_target is null or p_target<1 or p_target>10000 then raise exception 'invalid_mission_target'; end if;
  if char_length(btrim(coalesce(p_title,''))) not between 2 and 80 then raise exception 'invalid_mission_title'; end if;
  if char_length(btrim(coalesce(p_reward_title,''))) not between 2 and 120 then raise exception 'invalid_mission_reward'; end if;
  if p_starts_at is not null and p_ends_at is not null and p_ends_at<=p_starts_at then raise exception 'invalid_mission_dates'; end if;
  if p_mission_id is null then
    insert into public.shop_missions(shop_id,title,description,mission_type,target,reward_title,is_active,starts_at,ends_at)
    values(p_shop_id,btrim(p_title),left(btrim(coalesce(p_description,'')),300),p_mission_type,p_target,btrim(p_reward_title),coalesce(p_is_active,true),p_starts_at,p_ends_at)
    returning id into v_id;
  else
    update public.shop_missions set title=btrim(p_title),description=left(btrim(coalesce(p_description,'')),300),
      mission_type=p_mission_type,target=p_target,reward_title=btrim(p_reward_title),is_active=coalesce(p_is_active,true),
      starts_at=p_starts_at,ends_at=p_ends_at,updated_at=now()
    where id=p_mission_id and shop_id=p_shop_id returning id into v_id;
    if v_id is null then raise exception 'mission_not_found'; end if;
  end if;
  return v_id;
end;
$$;
revoke all on function public.save_shop_mission(uuid,uuid,text,text,text,integer,text,boolean,timestamptz,timestamptz) from public, anon, authenticated;
grant execute on function public.save_shop_mission(uuid,uuid,text,text,text,integer,text,boolean,timestamptz,timestamptz) to authenticated;

create or replace function public.delete_shop_mission(p_mission_id uuid,p_shop_id uuid)
returns boolean language plpgsql security definer set search_path to ''
as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if not (public.is_super_admin() or exists (
    select 1 from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=auth.uid()
  )) then raise exception 'shop_access_denied'; end if;
  delete from public.shop_missions where id=p_mission_id and shop_id=p_shop_id;
  return found;
end;
$$;
revoke all on function public.delete_shop_mission(uuid,uuid) from public, anon, authenticated;
grant execute on function public.delete_shop_mission(uuid,uuid) to authenticated;

create or replace function public.get_customer_shop_profile(p_token uuid)
returns jsonb language plpgsql stable security definer set search_path to ''
as $$
declare v jsonb;
begin
  select jsonb_build_object('name',s.name,'manager_name',s.manager_name,'phone',s.public_phone,'description',s.public_description,
    'address',s.public_address,'instagram',s.public_instagram,'services',s.public_services,'logo_url',s.public_logo_url)
  into v from public.customers c join public.shops s on s.id=c.shop_id
  where c.card_token=p_token and s.is_active=true;
  return v;
end;
$$;
revoke all on function public.get_customer_shop_profile(uuid) from public, anon, authenticated;
grant execute on function public.get_customer_shop_profile(uuid) to anon, authenticated;

create or replace function public.get_customer_missions(p_token uuid)
returns jsonb language plpgsql stable security definer set search_path to ''
as $$
declare v_customer public.customers%rowtype; v_result jsonb;
begin
  select c.* into v_customer from public.customers c join public.shops s on s.id=c.shop_id and s.is_active=true
  where c.card_token=p_token;
  if not found then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(x.item order by x.created_at desc),'[]'::jsonb) into v_result
  from (
    select m.created_at,jsonb_build_object('id',m.id,'title',m.title,'description',m.description,
      'mission_type',m.mission_type,'target',m.target,'reward_title',m.reward_title,'progress',p.progress,
      'completed',(p.progress>=m.target),'starts_at',m.starts_at,'ends_at',m.ends_at) as item
    from public.shop_missions m
    cross join lateral (
      select case m.mission_type
        when 'visits' then (select count(*)::integer from public.stamp_history h where h.customer_id=v_customer.id)
        when 'stamps' then (select coalesce(sum(h.amount),0)::integer from public.stamp_history h where h.customer_id=v_customer.id)
        when 'referrals' then (select count(*)::integer from public.customers r where r.referred_by_customer_id=v_customer.id)
        else 0 end as progress
    ) p
    where m.shop_id=v_customer.shop_id and m.is_active=true
      and (m.starts_at is null or m.starts_at<=now()) and (m.ends_at is null or m.ends_at>now())
  ) x;
  return v_result;
end;
$$;
revoke all on function public.get_customer_missions(uuid) from public, anon, authenticated;
grant execute on function public.get_customer_missions(uuid) to anon, authenticated;
