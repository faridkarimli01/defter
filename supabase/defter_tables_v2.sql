-- Dəftər v2: biznes profili cədvəli, məhsul növü, müştəri seqmenti, sifariş növü.
-- defter_tables.sql-dən sonra işə salın. Təkrar işə salmaq təhlükəsizdir.

create table if not exists public.businesses (
  user_id        uuid primary key references auth.users(id) on delete cascade,
  biz_name       text,
  owner          text,
  phone          text,
  city           text,
  sector         text,
  sells          text,   -- physical | online | both
  sells_label    text,
  delivery_mode  text,   -- courier | self
  delivery_label text,
  courier_fee    numeric(12,2),
  channels       text[],
  plan           text,
  next_order_no  integer,
  registered_at  timestamp,
  settings_updated_at timestamp,
  synced_at      timestamptz not null default now()
);
alter table public.businesses enable row level security;
drop policy if exists "own rows" on public.businesses;
create policy "own rows" on public.businesses for select using (user_id = auth.uid());

alter table public.products  add column if not exists type text;
alter table public.products  add column if not exists type_label text;
alter table public.customers add column if not exists segment text;
alter table public.customers add column if not exists segment_manual boolean default false;
alter table public.orders    add column if not exists kind text;
alter table public.orders    add column if not exists cancel_reason text;
alter table public.debts     add column if not exists customer_segment text;

create or replace function public.defter_normalize(u uuid, d jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  st jsonb := coalesce(d->'settings','{}'::jsonb);
  sl text := coalesce(nullif(d#>>'{settings,sells}',''),'physical');
begin
  delete from order_items where user_id = u;
  delete from debts       where user_id = u;
  delete from orders      where user_id = u;
  delete from customers   where user_id = u;
  delete from products    where user_id = u;
  delete from businesses  where user_id = u;
  if d is null then return; end if;

  insert into businesses (user_id,biz_name,owner,phone,city,sector,sells,sells_label,delivery_mode,delivery_label,
                          courier_fee,channels,plan,next_order_no,registered_at,settings_updated_at)
  values (u, st->>'bizName', st->>'owner', st->>'phone', st->>'city', st->>'sector', sl,
          case sl when 'online' then 'Onlayn məhsul / xidmət' when 'both' then 'Hər ikisi' else 'Fiziki məhsul' end,
          case when sl = 'online' then null else coalesce(nullif(st->>'dmode',''),'courier') end,
          case when sl = 'online' then 'Çatdırılma yoxdur'
               when st->>'dmode' = 'self' then 'Özüm çatdırıram' else 'Kuryer xidməti' end,
          defter_num(st->>'fee'),
          array(select jsonb_array_elements_text(coalesce(st->'channels','[]'::jsonb))),
          coalesce(nullif(st->>'plan',''),'standart'),
          defter_num(st->>'nextNo')::int, defter_ts(st->>'createdAt'), defter_ts(st->>'updatedAt'));

  insert into products (user_id,id,sku,name,type,type_label,price,cost,margin_pct,stock)
  select distinct on (p->>'id') u, p->>'id', p->>'sku', p->>'name', ty,
         case ty when 'online' then 'Onlayn' else 'Fiziki' end,
         defter_num(p->>'price'), defter_num(p->>'cost'),
         case when defter_num(p->>'price') > 0
              then round((defter_num(p->>'price') - defter_num(p->>'cost')) / defter_num(p->>'price') * 100, 1) end,
         case when ty = 'online' then null else defter_num(p->>'stock')::int end
  from jsonb_array_elements(coalesce(d->'products','[]'::jsonb)) p,
       lateral (select case when sl = 'both' then coalesce(nullif(p->>'type',''),'physical') else sl end as ty) t
  where p->>'id' is not null;

  insert into customers (user_id,id,name,phone,instagram,address,note,segment,segment_manual,created_at)
  select distinct on (c->>'id') u, c->>'id', c->>'name', c->>'phone', c->>'ig', c->>'address', c->>'note',
         nullif(c->>'segment',''), coalesce(c->>'segment','') <> '', defter_ts(c->>'createdAt')
  from jsonb_array_elements(coalesce(d->'customers','[]'::jsonb)) c
  where c->>'id' is not null;

  insert into order_items (user_id,order_id,line_no,order_no,product_id,product_name,qty,price,cost,line_total)
  select u, o->>'id', i.n::int, defter_num(o->>'no')::int, nullif(i.l->>'pid',''), i.l->>'name',
         defter_num(i.l->>'qty'), defter_num(i.l->>'price'), defter_num(i.l->>'cost'),
         defter_num(i.l->>'qty') * defter_num(i.l->>'price')
  from (select distinct on (x->>'id') x as o from jsonb_array_elements(coalesce(d->'orders','[]'::jsonb)) x where x->>'id' is not null) oo,
       lateral jsonb_array_elements(coalesce(o->'items','[]'::jsonb)) with ordinality as i(l, n);

  insert into orders (user_id,id,order_no,kind,customer_id,customer_name,customer_phone,channel,status,status_label,cancel_reason,
                      items_count,subtotal,discount,delivery_type,delivery_label,delivery_address,delivery_fee,
                      total,paid,debt,cost,profit,pay_method,note,created_at,updated_at)
  select u, o->>'id', defter_num(o->>'no')::int,
         case when o->>'kind' = 'online' then 'online' else 'physical' end,
         o->>'customerId', c.name, c.phone, o->>'channel', o->>'status',
         case o->>'status' when 'new' then 'Yeni' when 'conf' then 'Təsdiqləndi' when 'pack' then 'Hazırlanır'
              when 'ship' then 'Yolda'
              when 'done' then case when o->>'kind' = 'online' then 'Tamamlandı' else 'Çatdırıldı' end
              when 'cancel' then 'Ləğv edildi' else o->>'status' end,
         case when o->>'status' = 'cancel' then coalesce(nullif(o->>'cancelReason',''),'seller') end,
         coalesce(s.cnt,0), coalesce(s.sub,0), defter_num(o->>'discount'),
         o#>>'{delivery,type}',
         case o#>>'{delivery,type}' when 'kuryer' then 'Kuryer' when 'poct' then 'Poçt' when 'ozu' then 'Özü götürür'
              when 'self' then 'Özüm çatdırıram' when 'online' then 'Onlayn' end,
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

  update customers c set orders_count = a.n, total_spent = a.spent, debt = a.debt, last_order_at = a.last
  from (select customer_id, count(*) n, sum(total) spent, sum(debt) debt, max(created_at) last
        from orders where user_id = u and status <> 'cancel' group by customer_id) a
  where c.user_id = u and c.id = a.customer_id;

  -- seqment: əl ilə seçilibsə o, yoxsa tətbiqdəki avtomatik qayda
  update customers set segment = case when orders_count >= 3 or total_spent >= 200 then 'VIP'
                                      when orders_count <= 1 then 'Yeni' else 'Daimi' end
  where user_id = u and not segment_manual;

  insert into debts (user_id,order_id,order_no,customer_id,customer_name,customer_phone,customer_segment,status_label,order_date,total,paid,debt,pay_method)
  select o.user_id,o.id,o.order_no,o.customer_id,o.customer_name,o.customer_phone,c.segment,o.status_label,o.created_at,o.total,o.paid,o.debt,o.pay_method
  from orders o left join customers c on c.user_id = o.user_id and c.id = o.customer_id
  where o.user_id = u and o.debt > 0;
end $$;

revoke execute on function public.defter_normalize(uuid, jsonb) from public, anon, authenticated;

-- Mövcud məlumatı yenidən cədvəllərə köçür
select public.defter_normalize(user_id, data) from public.defter_state;
