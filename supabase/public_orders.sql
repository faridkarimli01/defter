-- Ledger Aze: ictimai sifariş (müştərilər satıcı seçib sifariş göndərir)
-- Mənbə: defter_state.data (hər biznesin JSON vəziyyəti).
-- Müştəri yalnız aşağıdakı funksiyalar vasitəsilə oxuyur/yazır; biznesin telefonu,
-- müştəriləri, sifarişləri və maya dəyəri heç vaxt açıq verilmir.

create or replace function public.ledger_num(t text) returns numeric
language sql immutable as $$
  select case when t ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' then t::numeric else 0 end
$$;

create or replace function public.ledger_is_public(d jsonb) returns boolean
language sql immutable as $$
  select coalesce(d->'settings'->>'bizName','') <> ''
     and d->'settings'->>'createdAt' is not null
     and coalesce(d->'settings'->>'publicShop','true') <> 'false'
$$;

-- Satıcılar siyahısı
create or replace function public.ledger_shops()
returns table(id uuid, name text, sector text, city text, sells text, dmode text, fee numeric, products int)
language sql stable security definer set search_path = public as $$
  select s.user_id,
         s.data->'settings'->>'bizName',
         coalesce(nullif(s.data->'settings'->>'sector',''),'Digər'),
         coalesce(s.data->'settings'->>'city',''),
         coalesce(s.data->'settings'->>'sells','physical'),
         coalesce(s.data->'settings'->>'dmode','courier'),
         public.ledger_num(s.data->'settings'->>'fee'),
         (select count(*)::int from jsonb_array_elements(case when jsonb_typeof(s.data->'products')='array' then s.data->'products' else '[]'::jsonb end) p
           where coalesce(p->>'name','') <> '')
  from public.defter_state s
  where public.ledger_is_public(s.data)
  order by 8 desc, 2
$$;

-- Bir satıcının açıq məlumatı və məhsulları
create or replace function public.ledger_shop(shop uuid)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', s.user_id,
    'name', s.data->'settings'->>'bizName',
    'sector', coalesce(nullif(s.data->'settings'->>'sector',''),'Digər'),
    'city', coalesce(s.data->'settings'->>'city',''),
    'sells', coalesce(s.data->'settings'->>'sells','physical'),
    'dmode', coalesce(s.data->'settings'->>'dmode','courier'),
    'fee', public.ledger_num(s.data->'settings'->>'fee'),
    'products', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', p->>'id',
               'name', p->>'name',
               'price', public.ledger_num(p->>'price'),
               'type', coalesce(p->>'type','physical')) order by p->>'name')
      from jsonb_array_elements(case when jsonb_typeof(s.data->'products')='array' then s.data->'products' else '[]'::jsonb end) p
      where coalesce(p->>'name','') <> ''), '[]'::jsonb))
  from public.defter_state s
  where s.user_id = shop and public.ledger_is_public(s.data)
$$;

-- Gələn ictimai sifarişlər (satıcı panelinə düşənə qədər burada gözləyir)
create table if not exists public.public_orders (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references auth.users(id) on delete cascade,
  payload jsonb not null,
  status text not null default 'pending' check (status in ('pending','imported','rejected')),
  created_at timestamptz not null default now()
);
create index if not exists public_orders_shop_status on public.public_orders (shop_id, status, created_at);
alter table public.public_orders enable row level security;
drop policy if exists "shop reads own" on public.public_orders;
create policy "shop reads own" on public.public_orders for select using (shop_id = auth.uid());
drop policy if exists "shop updates own" on public.public_orders;
create policy "shop updates own" on public.public_orders for update using (shop_id = auth.uid()) with check (shop_id = auth.uid());
-- insert siyasəti yoxdur: yazı yalnız ledger_place_order funksiyası ilə

create or replace function public.ledger_place_order(shop uuid, payload jsonb)
returns text
language plpgsql security definer set search_path = public as $$
declare
  new_id uuid;
  phone text := regexp_replace(coalesce(payload->>'phone',''), '\D', '', 'g');
begin
  if not exists (select 1 from public.defter_state s where s.user_id = shop and public.ledger_is_public(s.data)) then
    raise exception 'shop_not_found';
  end if;
  if length(payload::text) > 20000 then raise exception 'too_large'; end if;
  if length(trim(coalesce(payload->>'name',''))) < 2 or length(phone) < 9 then raise exception 'invalid_contact'; end if;
  if jsonb_typeof(payload->'items') <> 'array' or jsonb_array_length(payload->'items') = 0 or jsonb_array_length(payload->'items') > 50 then
    raise exception 'invalid_items';
  end if;
  if (select count(*) from public.public_orders o
      where o.shop_id = shop and o.created_at > now() - interval '10 minutes'
        and regexp_replace(coalesce(o.payload->>'phone',''), '\D', '', 'g') = phone) >= 5 then
    raise exception 'rate_limited';
  end if;
  if (select count(*) from public.public_orders o where o.shop_id = shop and o.created_at > now() - interval '1 hour') >= 200 then
    raise exception 'rate_limited';
  end if;
  insert into public.public_orders (shop_id, payload)
  values (shop, payload || jsonb_build_object('receivedAt', now()))
  returning id into new_id;
  return upper(substr(replace(new_id::text,'-',''), 1, 6));
end
$$;

revoke all on function public.ledger_place_order(uuid, jsonb) from public;
grant execute on function public.ledger_shops() to anon, authenticated;
grant execute on function public.ledger_shop(uuid) to anon, authenticated;
grant execute on function public.ledger_place_order(uuid, jsonb) to anon, authenticated;
