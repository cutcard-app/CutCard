-- CUTCARD: accurate mission progress and automatic one-time gift rewards
alter table public.shop_missions
  add column if not exists reward_type text not null default 'service',
  add column if not exists reward_amount bigint,
  add column if not exists reward_service_name text;
update public.shop_missions set reward_service_name=coalesce(nullif(btrim(reward_service_name),''),reward_title)
where reward_type='service' and coalesce(reward_service_name,'')='';
alter table public.shop_missions drop constraint if exists shop_missions_reward_type_check;
alter table public.shop_missions add constraint shop_missions_reward_type_check check(reward_type in ('service','credit'));
alter table public.shop_missions drop constraint if exists shop_missions_reward_config_check;
alter table public.shop_missions add constraint shop_missions_reward_config_check check(
 (reward_type='service' and reward_service_name is not null and char_length(btrim(reward_service_name)) between 2 and 100 and reward_amount is null)
 or (reward_type='credit' and reward_amount between 1000 and 1000000000 and reward_service_name is null)
);
create table if not exists public.mission_reward_claims(
 id uuid primary key default gen_random_uuid(),
 mission_id uuid not null references public.shop_missions(id) on delete cascade,
 shop_id uuid not null references public.shops(id) on delete cascade,
 customer_id uuid not null references public.customers(id) on delete cascade,
 gift_card_id uuid references public.gift_cards(id) on delete set null,
 claimed_at timestamptz not null default now(),
 unique(mission_id,customer_id)
);
create index if not exists mission_reward_claims_customer_idx on public.mission_reward_claims(customer_id,claimed_at desc);
alter table public.mission_reward_claims enable row level security;
revoke all on table public.mission_reward_claims from public,anon,authenticated;

drop function if exists public.save_shop_mission(uuid,uuid,text,text,text,integer,text,boolean,timestamptz,timestamptz);
create function public.save_shop_mission(
 p_mission_id uuid,p_shop_id uuid,p_title text,p_description text,p_mission_type text,p_target integer,
 p_reward_title text,p_reward_type text,p_reward_amount bigint,p_reward_service_name text,
 p_is_active boolean,p_starts_at timestamptz,p_ends_at timestamptz
) returns uuid language plpgsql security definer set search_path to ''
as $$
declare v_id uuid; v_service text:=nullif(btrim(coalesce(p_reward_service_name,'')),'');
begin
 if auth.uid() is null then raise exception 'not_authenticated'; end if;
 if not (public.is_super_admin() or exists(select 1 from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=auth.uid())) then raise exception 'shop_access_denied'; end if;
 if p_mission_type not in ('visits','stamps','referrals') then raise exception 'invalid_mission_type'; end if;
 if p_target is null or p_target<1 or p_target>10000 then raise exception 'invalid_mission_target'; end if;
 if char_length(btrim(coalesce(p_title,''))) not between 2 and 80 then raise exception 'invalid_mission_title'; end if;
 if char_length(btrim(coalesce(p_reward_title,''))) not between 2 and 120 then raise exception 'invalid_mission_reward'; end if;
 if p_reward_type not in ('service','credit') then raise exception 'invalid_reward_type'; end if;
 if p_reward_type='service' and (v_service is null or char_length(v_service)>100 or p_reward_amount is not null) then raise exception 'invalid_service_reward'; end if;
 if p_reward_type='credit' and (p_reward_amount is null or p_reward_amount<1000 or p_reward_amount>1000000000 or v_service is not null) then raise exception 'invalid_credit_reward'; end if;
 if p_starts_at is not null and p_ends_at is not null and p_ends_at<=p_starts_at then raise exception 'invalid_mission_dates'; end if;
 if p_mission_id is null then
  insert into public.shop_missions(shop_id,title,description,mission_type,target,reward_title,reward_type,reward_amount,reward_service_name,is_active,starts_at,ends_at)
  values(p_shop_id,btrim(p_title),left(btrim(coalesce(p_description,'')),300),p_mission_type,p_target,btrim(p_reward_title),p_reward_type,p_reward_amount,v_service,coalesce(p_is_active,true),p_starts_at,p_ends_at)
  returning id into v_id;
 else
  update public.shop_missions set title=btrim(p_title),description=left(btrim(coalesce(p_description,'')),300),mission_type=p_mission_type,target=p_target,
   reward_title=btrim(p_reward_title),reward_type=p_reward_type,reward_amount=p_reward_amount,reward_service_name=v_service,
   is_active=coalesce(p_is_active,true),starts_at=p_starts_at,ends_at=p_ends_at,updated_at=now()
  where id=p_mission_id and shop_id=p_shop_id returning id into v_id;
  if v_id is null then raise exception 'mission_not_found'; end if;
 end if;
 return v_id;
end;
$$;
revoke all on function public.save_shop_mission(uuid,uuid,text,text,text,integer,text,text,bigint,text,boolean,timestamptz,timestamptz) from public,anon,authenticated;
grant execute on function public.save_shop_mission(uuid,uuid,text,text,text,integer,text,text,bigint,text,boolean,timestamptz,timestamptz) to authenticated;

create or replace function public.list_shop_missions(p_shop_id uuid)
returns jsonb language plpgsql stable security definer set search_path to ''
as $$
begin
 if auth.uid() is null then raise exception 'not_authenticated'; end if;
 if not (public.is_super_admin() or exists(select 1 from public.shop_members sm where sm.shop_id=p_shop_id and sm.user_id=auth.uid())) then raise exception 'shop_access_denied'; end if;
 return coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'title',m.title,'description',m.description,'mission_type',m.mission_type,'target',m.target,
 'reward_title',m.reward_title,'reward_type',m.reward_type,'reward_amount',m.reward_amount,'reward_service_name',m.reward_service_name,
 'is_active',m.is_active,'starts_at',m.starts_at,'ends_at',m.ends_at,'created_at',m.created_at) order by m.created_at desc)
 from public.shop_missions m where m.shop_id=p_shop_id),'[]'::jsonb);
end;
$$;
revoke all on function public.list_shop_missions(uuid) from public,anon,authenticated;
grant execute on function public.list_shop_missions(uuid) to authenticated;

create or replace function public.evaluate_shop_mission_rewards(p_customer_id uuid)
returns void language plpgsql security definer set search_path to ''
as $$
declare v_customer public.customers%rowtype; m record; v_progress integer; v_claim_id uuid; v_gift_id uuid; v_code text;
begin
 select * into v_customer from public.customers where id=p_customer_id;
 if not found then return; end if;
 for m in select * from public.shop_missions where shop_id=v_customer.shop_id and is_active=true
  and (starts_at is null or starts_at<=now()) and (ends_at is null or ends_at>now())
 loop
  v_progress:=case m.mission_type
   when 'visits' then (select count(*)::integer from public.appointments a where a.customer_id=v_customer.id and a.shop_id=v_customer.shop_id and a.status='completed')
   when 'stamps' then (select coalesce(sum(h.amount),0)::integer from public.stamp_history h where h.customer_id=v_customer.id)
   when 'referrals' then (select count(*)::integer from public.customers r where r.shop_id=v_customer.shop_id and r.referred_by_customer_id=v_customer.id)
   else 0 end;
  if v_progress<m.target then continue; end if;
  v_claim_id:=null;
  insert into public.mission_reward_claims(mission_id,shop_id,customer_id) values(m.id,v_customer.shop_id,v_customer.id)
  on conflict(mission_id,customer_id) do nothing returning id into v_claim_id;
  if v_claim_id is null then continue; end if;
  loop
   v_code:='CUT-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
   exit when not exists(select 1 from public.gift_cards g where g.code=v_code);
  end loop;
  insert into public.gift_cards(shop_id,customer_id,code,gift_type,amount,service_name,recipient_name,recipient_phone,note,expires_at,created_by)
  values(v_customer.shop_id,v_customer.id,v_code,m.reward_type,case when m.reward_type='credit' then m.reward_amount else null end,
   case when m.reward_type='service' then m.reward_service_name else null end,coalesce(v_customer.profile_display_name,v_customer.name),
   v_customer.phone,'پاداش مأموریت: '||m.title,null,null) returning id into v_gift_id;
  update public.mission_reward_claims set gift_card_id=v_gift_id where id=v_claim_id;
  begin perform public._cutcard_dispatch_push(v_customer.shop_id,v_gift_id,'gift_received');
  exception when others then raise warning 'Mission reward created but push dispatch failed: %',sqlerrm; end;
 end loop;
end;
$$;
revoke all on function public.evaluate_shop_mission_rewards(uuid) from public,anon,authenticated;

create or replace function public.cutcard_evaluate_mission_after_event()
returns trigger language plpgsql security definer set search_path to ''
as $$
begin
 if tg_table_name='appointments' then
  if new.status='completed' then perform public.evaluate_shop_mission_rewards(new.customer_id); end if;
 elsif tg_table_name='stamp_history' then
  perform public.evaluate_shop_mission_rewards(new.customer_id);
 elsif tg_table_name='customers' then
  if new.referred_by_customer_id is not null then perform public.evaluate_shop_mission_rewards(new.referred_by_customer_id); end if;
 end if;
 return new;
end;
$$;
revoke all on function public.cutcard_evaluate_mission_after_event() from public,anon,authenticated;
drop trigger if exists cutcard_mission_after_appointment on public.appointments;
create trigger cutcard_mission_after_appointment after insert or update of status on public.appointments for each row when(new.status='completed') execute function public.cutcard_evaluate_mission_after_event();
drop trigger if exists cutcard_mission_after_stamp on public.stamp_history;
create trigger cutcard_mission_after_stamp after insert on public.stamp_history for each row execute function public.cutcard_evaluate_mission_after_event();
drop trigger if exists cutcard_mission_after_referral on public.customers;
create trigger cutcard_mission_after_referral after insert or update of referred_by_customer_id on public.customers for each row when(new.referred_by_customer_id is not null) execute function public.cutcard_evaluate_mission_after_event();

create or replace function public.get_customer_missions(p_token uuid)
returns jsonb language plpgsql volatile security definer set search_path to ''
as $$
declare v_customer public.customers%rowtype; v_result jsonb;
begin
 select c.* into v_customer from public.customers c join public.shops s on s.id=c.shop_id and s.is_active=true where c.card_token=p_token;
 if not found then return '[]'::jsonb; end if;
 perform public.evaluate_shop_mission_rewards(v_customer.id);
 select coalesce(jsonb_agg(x.item order by x.created_at desc),'[]'::jsonb) into v_result
 from (
  select m.created_at,jsonb_build_object('id',m.id,'title',m.title,'description',m.description,'mission_type',m.mission_type,'target',m.target,
   'reward_title',m.reward_title,'reward_type',m.reward_type,'progress',p.progress,'completed',(p.progress>=m.target),
   'reward_issued',(cl.gift_card_id is not null),'gift_code',g.code,'gift_type',g.gift_type,'gift_amount',g.amount,
   'gift_service_name',g.service_name,'starts_at',m.starts_at,'ends_at',m.ends_at) as item
  from public.shop_missions m
  cross join lateral(select case m.mission_type
   when 'visits' then (select count(*)::integer from public.appointments a where a.customer_id=v_customer.id and a.shop_id=v_customer.shop_id and a.status='completed')
   when 'stamps' then (select coalesce(sum(h.amount),0)::integer from public.stamp_history h where h.customer_id=v_customer.id)
   when 'referrals' then (select count(*)::integer from public.customers r where r.shop_id=v_customer.shop_id and r.referred_by_customer_id=v_customer.id)
   else 0 end as progress) p
  left join public.mission_reward_claims cl on cl.mission_id=m.id and cl.customer_id=v_customer.id
  left join public.gift_cards g on g.id=cl.gift_card_id
  where m.shop_id=v_customer.shop_id and m.is_active=true and (m.starts_at is null or m.starts_at<=now()) and (m.ends_at is null or m.ends_at>now())
 ) x;
 return v_result;
end;
$$;
revoke all on function public.get_customer_missions(uuid) from public,anon,authenticated;
grant execute on function public.get_customer_missions(uuid) to anon,authenticated;
notify pgrst,'reload schema';
