-- ============================================================
--  المرحلة 5: مكونات الأصناف + التحكم بالموقع + دفتر الأستاذ + طلبات الموظفين من الآيباد
-- ============================================================
alter table public.items    add column if not exists ingredients    text not null default '';
alter table public.items    add column if not exists ingredients_en text not null default '';
alter table public.settings add column if not exists site jsonb not null default '{}'::jsonb;

-- ---------- دفتر الأستاذ ----------
create table if not exists public.ledger (
  id         uuid primary key default gen_random_uuid(),
  entry_date date not null default ((now() at time zone 'Asia/Bangkok')::date),
  kind       text not null check (kind in ('income','expense')),
  category   text not null default '',
  amount     int  not null check (amount > 0),
  note       text not null default '',
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid()
);
create index if not exists ledger_date_idx on public.ledger(entry_date);
alter table public.ledger enable row level security;
drop policy if exists ledger_read on public.ledger;
create policy ledger_read on public.ledger for select to authenticated using (public.can_reports());
drop policy if exists ledger_insert on public.ledger;
create policy ledger_insert on public.ledger for insert to authenticated with check (public.can_reports());
drop policy if exists ledger_delete on public.ledger;
create policy ledger_delete on public.ledger for delete to authenticated using (public.is_admin());
grant select, insert, delete on public.ledger to authenticated;
grant all on public.ledger to service_role;

-- ---------- إنشاء الطلب ----------
-- الزبون: يخضع لحدود الطلبات ويبدأ طلبه "جديد".
-- الموظف (مدير/استقبال) من شاشة الآيباد: بدون حدود، وطلبه يروح للمطبخ مباشرة "قيد التحضير".
create or replace function public.place_order(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s        public.settings;
  o        public.orders;
  r        record;
  v_staff  boolean := coalesce(public.my_role() in ('admin','reception'), false);
  v_type   text := p->>'type';
  v_name   text := trim(coalesce(p->>'name',''));
  v_phone  text := regexp_replace(coalesce(p->>'phone',''), '\D', '', 'g');
  v_table  text := left(trim(coalesce(p->>'table_no','')), 20);
  v_lines  jsonb := '[]'::jsonb;
  v_sub    int := 0;
  v_fee    int := 0;
  v_count  int;
  v_recent int;
begin
  select * into s from public.settings where id = 1;
  if not s.accepting_orders and not v_staff then raise exception 'CLOSED'; end if;
  if v_type is null or v_type not in ('delivery','pickup','dinein') then raise exception 'BAD_TYPE'; end if;

  if length(v_name) < 2 then
    if v_type = 'dinein' and v_table <> '' then v_name := 'طاولة ' || v_table;
    else raise exception 'BAD_CUSTOMER'; end if;
  end if;
  -- الجوال إلزامي للتوصيل والاستلام؛ داخل المطعم يكفي رقم الطاولة
  if v_type <> 'dinein' and length(v_phone) < 7 then raise exception 'BAD_CUSTOMER'; end if;
  if length(v_phone) between 1 and 6 then raise exception 'BAD_CUSTOMER'; end if;
  if v_type = 'dinein' and length(v_phone) = 0 and v_table = '' then raise exception 'BAD_CUSTOMER'; end if;

  -- حدود الطلبات خلال 10 دقائق (للزبائن فقط): 3 لنفس الجوال، 5 لنفس الطاولة بدون جوال، 60 للمطعم كله
  if not v_staff then
    select count(*) into v_recent from public.orders where created_at > now() - interval '10 minutes';
    if v_recent >= 60 then raise exception 'TOO_MANY'; end if;
    if length(v_phone) >= 7 then
      select count(*) into v_recent from public.orders
      where created_at > now() - interval '10 minutes' and regexp_replace(phone, '\D', '', 'g') = v_phone;
      if v_recent >= 3 then raise exception 'TOO_MANY'; end if;
    else
      select count(*) into v_recent from public.orders
      where created_at > now() - interval '10 minutes' and type = 'dinein' and table_no = v_table and phone = '';
      if v_recent >= 5 then raise exception 'TOO_MANY'; end if;
    end if;
  end if;

  if jsonb_typeof(p->'items') is distinct from 'array' then raise exception 'EMPTY'; end if;
  v_count := jsonb_array_length(p->'items');
  if v_count = 0 or v_count > 80 then raise exception 'EMPTY'; end if;

  for r in
    select i.id, i.name, i.en, i.price, i.available, (e->>'qty')::int as qty
    from jsonb_array_elements(p->'items') e
    join public.items i on i.id = e->>'id'
  loop
    if r.price is null or not r.available then raise exception 'UNAVAILABLE:%', r.name; end if;
    if r.qty is null or r.qty < 1 or r.qty > 50 then raise exception 'BAD_QTY'; end if;
    v_lines := v_lines || jsonb_build_object('id', r.id, 'name', r.name, 'en', r.en, 'price', r.price, 'qty', r.qty);
    v_sub := v_sub + r.price * r.qty;
  end loop;
  if jsonb_array_length(v_lines) <> v_count then raise exception 'UNKNOWN_ITEM'; end if;

  if v_type = 'delivery' then
    if length(trim(coalesce(p->>'address',''))) < 3 then raise exception 'BAD_ADDRESS'; end if;
    v_fee := s.delivery_fee;
  end if;

  insert into public.orders(status, type, customer_name, phone, address, room, table_no, notes, lines, subtotal, delivery_fee, total)
  values (
    case when v_staff then 'preparing' else 'new' end,
    v_type,
    left(v_name, 80),
    left(trim(coalesce(p->>'phone','')), 30),
    left(trim(coalesce(p->>'address','')), 200),
    left(trim(coalesce(p->>'room','')), 20),
    v_table,
    left(trim(coalesce(p->>'notes','')), 500),
    v_lines, v_sub, v_fee, v_sub + v_fee
  )
  returning * into o;

  return jsonb_build_object('order_no', o.order_no, 'token', o.track_token, 'total', o.total, 'status', o.status);
end;
$$;
