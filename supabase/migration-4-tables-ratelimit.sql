-- ============================================================
--  المرحلة 4: طلب الطاولة بدون جوال + حماية من الطلبات الوهمية
-- ============================================================
create or replace function public.place_order(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s        public.settings;
  o        public.orders;
  r        record;
  v_type   text := p->>'type';
  v_phone  text := regexp_replace(coalesce(p->>'phone',''), '\D', '', 'g');
  v_table  text := left(trim(coalesce(p->>'table_no','')), 20);
  v_lines  jsonb := '[]'::jsonb;
  v_sub    int := 0;
  v_fee    int := 0;
  v_count  int;
  v_recent int;
begin
  select * into s from public.settings where id = 1;
  if not s.accepting_orders then raise exception 'CLOSED'; end if;
  if v_type is null or v_type not in ('delivery','pickup','dinein') then raise exception 'BAD_TYPE'; end if;
  if length(trim(coalesce(p->>'name',''))) < 2 then raise exception 'BAD_CUSTOMER'; end if;
  -- الجوال إلزامي للتوصيل والاستلام؛ داخل المطعم يكفي رقم الطاولة
  if v_type <> 'dinein' and length(v_phone) < 7 then raise exception 'BAD_CUSTOMER'; end if;
  if length(v_phone) between 1 and 6 then raise exception 'BAD_CUSTOMER'; end if;
  if v_type = 'dinein' and length(v_phone) = 0 and v_table = '' then raise exception 'BAD_CUSTOMER'; end if;

  -- حدود الطلبات خلال 10 دقائق: 3 لنفس الجوال، 5 لنفس الطاولة بدون جوال، 60 للمطعم كله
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

  insert into public.orders(type, customer_name, phone, address, room, table_no, notes, lines, subtotal, delivery_fee, total)
  values (
    v_type,
    left(trim(p->>'name'), 80),
    left(trim(coalesce(p->>'phone','')), 30),
    left(trim(coalesce(p->>'address','')), 200),
    left(trim(coalesce(p->>'room','')), 20),
    v_table,
    left(trim(coalesce(p->>'notes','')), 500),
    v_lines, v_sub, v_fee, v_sub + v_fee
  )
  returning * into o;

  return jsonb_build_object('order_no', o.order_no, 'token', o.track_token, 'total', o.total);
end;
$$;
