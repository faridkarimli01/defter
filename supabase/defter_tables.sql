-- Dəftər: hər istifadəçinin məlumatını ayrıca cədvəllərə açır.
-- Mənbə defter_state.data (JSON) olaraq qalır; bu trigger hər yazılışda
-- products, customers, orders, order_items və debts cədvəllərini yeniləyir.

create or replace function public.defter_num(t text) returns numeric
language sql immutable as $$
  select case when t ~ '^\s*-?[0-9]+(\.[0-9]+)?\s*$' then t::numeric else 0 end
$$;

create or replace function public.defter_ts(t text) returns timestamp
language sql immutable as $$
  select case when t ~ '^\d{4}-\d{2}-\d{2}' then left(t,19)::timestamp end
$$;

create table if not exists public.products (
  user_id    uuid not null references auth.users(id) on delete cascade,
  id         text not null,
  sku        text,
  name       text,
  price      numeric(12,2),
  cost       numeric(12,2),
  margin_pct numeric(6,1),
  stock      integer,
  synced_at  timestamptz not null default now(),
  primary key (user_id, id)
);

create table if not exists public.customers (
  user_id       uuid not null references auth.users(id) on delete cascade,
  id            text not null,
  name          text,
  phone         text,
  instagram     text,
  address       text,
  note          text,
  orders_count  integer default 0,
  total_spent   numeric(12,2) default 0,
  debt          numeric(12,2) default 0,
  last_order_at timestamp,
  created_at    timestamp,
  synced_at     timestamptz not null default now(),
  primary key (user_id, id)
);

create table if not exists public.orders (
  user_id          uuid not null references auth.users(id) on delete cascade,
  id               text not null,
  order_no         integer,
  customer_id      text,
  customer_name    text,
  customer_phone   text,
  channel          text,
  status           text,
  status_label     text,
  items_count      integer,
  subtotal         numeric(12,2),
  discount         numeric(12,2),
  delivery_type    text,
  delivery_label   text,
  delivery_address text,
  delivery_fee     numeric(12,2),
  total            numeric(12,2),
  paid             numeric(12,2),
  debt             numeric(12,2),
  cost             numeric(12,2),
  profit           numeric(12,2),
  pay_method       text,
  note             text,
  created_at       timestamp,
  updated_at       timestamp,
  synced_at        timestamptz not null default now(),
  primary key (user_id, id)
);

create table if not exists public.order_items (
  user_id      uuid not null references auth.users(id) on delete cascade,
  order_id     text not null,
  line_no      integer not null,
  order_no     integer,
  product_id   text,
  product_name text,
  qty          numeric(12,2),
  price        numeric(12,2),
  cost         numeric(12,2),
  line_total   numeric(12,2),
  primary key (user_id, order_id, line_no)
);

create table if not exists public.debts (
  user_id        uuid not null references auth.users(id) on delete cascade,
  order_id       text not null,
  order_no       integer,
  customer_id    text,
  customer_name  text,
  customer_phone text,
  status_label   text,
  order_date     timestamp,
  total          numeric(12,2),
  paid           numeric(12,2),
  debt           numeric(12,2),
  pay_method     text,
  synced_at      timestamptz not null default now(),
  primary key (user_id, order_id)
);

-- Hər istifadəçi yalnız öz sətirlərini görür; yazı yalnız trigger vasitəsilədir.
do $$
declare t text;
begin
  foreach t in array array['products','customers','orders','order_items','debts'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "own rows" on public.%I', t);
    execute format('create policy "own rows" on public.%I for select using (user_id = auth.uid())', t);
  end loop;
end $$;

create or replace function public.defter_normalize(u uuid, d jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from order_items where user_id = u;
  delete from debts       where user_id = u;
  delete from orders      where user_id = u;
  delete from customers   where user_id = u;
  delete from products    where user_id = u;
  if d is null then return; end if;

  insert into products (user_id,id,sku,name,price,cost,margin_pct,stock)
  select distinct on (p->>'id') u, p->>'id', p->>'sku', p->>'name',
         defter_num(p->>'price'), defter_num(p->>'cost'),
         case when defter_num(p->>'price') > 0
              then round((defter_num(p->>'price') - defter_num(p->>'cost')) / defter_num(p->>'price') * 100, 1) end,
         defter_num(p->>'stock')::int
  from jsonb_array_elements(coalesce(d->'products','[]'::jsonb)) p
  where p->>'id' is not null;

  insert into customers (user_id,id,name,phone,instagram,address,note,created_at)
  select distinct on (c->>'id') u, c->>'id', c->>'name', c->>'phone', c->>'ig', c->>'address', c->>'note',
         defter_ts(c->>'createdAt')
  from jsonb_array_elements(coalesce(d->'customers','[]'::jsonb)) c
  where c->>'id' is not null;

  insert into order_items (user_id,order_id,line_no,order_no,product_id,product_name,qty,price,cost,line_total)
  select u, o->>'id', i.n::int, defter_num(o->>'no')::int, nullif(i.l->>'pid',''), i.l->>'name',
         defter_num(i.l->>'qty'), defter_num(i.l->>'price'), defter_num(i.l->>'cost'),
         defter_num(i.l->>'qty') * defter_num(i.l->>'price')
  from (select distinct on (x->>'id') x as o from jsonb_array_elements(coalesce(d->'orders','[]'::jsonb)) x where x->>'id' is not null) oo,
       lateral jsonb_array_elements(coalesce(o->'items','[]'::jsonb)) with ordinality as i(l, n);

  insert into orders (user_id,id,order_no,customer_id,customer_name,customer_phone,channel,status,status_label,
                      items_count,subtotal,discount,delivery_type,delivery_label,delivery_address,delivery_fee,
                      total,paid,debt,cost,profit,pay_method,note,created_at,updated_at)
  select u, o->>'id', defter_num(o->>'no')::int, o->>'customerId', c.name, c.phone, o->>'channel', o->>'status',
         case o->>'status' when 'new' then 'Yeni' when 'conf' then 'Təsdiqləndi' when 'pack' then 'Hazırlanır'
              when 'ship' then 'Yolda' when 'done' then 'Çatdırıldı' when 'cancel' then 'Ləğv edildi' else o->>'status' end,
         coalesce(s.cnt,0), coalesce(s.sub,0), defter_num(o->>'discount'),
         o#>>'{delivery,type}',
         case o#>>'{delivery,type}' when 'kuryer' then 'Kuryer' when 'poct' then 'Poçt' when 'ozu' then 'Özü götürür' end,
         o#>>'{delivery,address}', defter_num(o#>>'{delivery,fee}'),
         t.total, defter_num(o->>'paid'),
         case when o->>'status' = 'cancel' then 0 else greatest(0, round(t.total - defter_num(o->>'paid'), 2)) end,
         coalesce(s.cost,0), t.net - coalesce(s.cost,0),
         o->>'payMethod', o->>'note', defter_ts(o->>'createdAt'), defter_ts(o->>'updatedAt')
  from (select distinct on (x->>'id') x as o from jsonb_array_elements(coalesce(d->'orders','[]'::jsonb)) x where x->>'id' is not null) oo
  left join lateral (select count(*)::int cnt, sum(qty*price) sub, sum(qty*cost) cost
                     from order_items it where it.user_id = u and it.order_id = oo.o->>'id') s on true
  left join customers c on c.user_id = u and c.id = oo.o->>'customerId',
  lateral (select greatest(0, coalesce(s.sub,0) - defter_num(o->>'discount')) as net) n,
  lateral (select n.net + defter_num(o#>>'{delivery,fee}') as total, n.net) t;

  insert into debts (user_id,order_id,order_no,customer_id,customer_name,customer_phone,status_label,order_date,total,paid,debt,pay_method)
  select user_id,id,order_no,customer_id,customer_name,customer_phone,status_label,created_at,total,paid,debt,pay_method
  from orders where user_id = u and debt > 0;

  update customers c set orders_count = a.n, total_spent = a.spent, debt = a.debt, last_order_at = a.last
  from (select customer_id, count(*) n, sum(total) spent, sum(debt) debt, max(created_at) last
        from orders where user_id = u and status <> 'cancel' group by customer_id) a
  where c.user_id = u and c.id = a.customer_id;
end $$;

create or replace function public.defter_state_sync() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if tg_op = 'DELETE' then
      perform defter_normalize(old.user_id, null);
      return old;
    end if;
    perform defter_normalize(new.user_id, new.data);
  exception when others then
    -- cədvəllərin yenilənməsi alınmasa da, əsas yaddaşa yazı dayanmasın
    raise warning 'defter_normalize failed for %: %', coalesce(new.user_id, old.user_id), sqlerrm;
  end;
  return coalesce(new, old);
end $$;

drop trigger if exists defter_state_sync on public.defter_state;
create trigger defter_state_sync
after insert or update or delete on public.defter_state
for each row execute function public.defter_state_sync();

revoke execute on function public.defter_normalize(uuid, jsonb) from public, anon, authenticated;

-- Mövcud məlumatı bir dəfə cədvəllərə köçür
select public.defter_normalize(user_id, data) from public.defter_state;
