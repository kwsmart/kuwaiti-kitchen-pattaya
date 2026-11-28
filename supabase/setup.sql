-- ============================================================
--  المطبخ الكويتي — بتايا | قاعدة البيانات (Supabase / Postgres)
--  يُلصق هذا الملف كاملاً في: Supabase → SQL Editor → Run
--  آمن لإعادة التشغيل: لا يحذف بيانات موجودة.
-- ============================================================

-- ---------- الجداول ----------
create table if not exists public.staff (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.categories (
  id     text primary key,
  name   text not null,
  art    text not null default 'rice',
  banner text,
  sort   int  not null default 0,
  active boolean not null default true
);

create table if not exists public.items (
  id          text primary key default ('i' || replace(gen_random_uuid()::text, '-', '')),
  category_id text not null references public.categories(id) on delete restrict,
  name        text not null,
  en          text not null default '',
  descr       text not null default '',
  price       int  check (price is null or price >= 0),
  img         text,
  available   boolean not null default true,
  sort        int  not null default 0,
  created_at  timestamptz not null default now()
);
create index if not exists items_category_idx on public.items(category_id, sort);

create table if not exists public.settings (
  id               int primary key default 1 check (id = 1),
  accepting_orders boolean not null default true,
  delivery_fee     int  not null default 0 check (delivery_fee >= 0),
  notice           text not null default ''
);
insert into public.settings(id) values (1) on conflict (id) do nothing;

create sequence if not exists public.order_no_seq start 1001;

create table if not exists public.orders (
  id            uuid primary key default gen_random_uuid(),
  order_no      bigint not null unique default nextval('public.order_no_seq'),
  track_token   uuid   not null unique default gen_random_uuid(),
  created_at    timestamptz not null default now(),
  status        text not null default 'new'
                check (status in ('new','preparing','ready','delivering','done','cancelled')),
  type          text not null check (type in ('delivery','pickup','dinein')),
  customer_name text not null,
  phone         text not null,
  address       text not null default '',
  room          text not null default '',
  table_no      text not null default '',
  notes         text not null default '',
  lines         jsonb not null,
  subtotal      int not null,
  delivery_fee  int not null default 0,
  total         int not null
);
create index if not exists orders_created_idx on public.orders(created_at desc);

-- ---------- الصلاحيات ----------
create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.staff where user_id = auth.uid());
$$;

-- أول مستخدم يسجّل دخوله في لوحة التحكم يصير مديراً، وبعدها لا أحد يُضاف تلقائياً.
create or replace function public.claim_first_admin()
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return false; end if;
  lock table public.staff in exclusive mode;
  if not exists (select 1 from public.staff) then
    insert into public.staff(user_id) values (auth.uid());
  end if;
  return exists (select 1 from public.staff where user_id = auth.uid());
end;
$$;

alter table public.staff      enable row level security;
alter table public.categories enable row level security;
alter table public.items      enable row level security;
alter table public.settings   enable row level security;
alter table public.orders     enable row level security;

drop policy if exists staff_read on public.staff;
create policy staff_read on public.staff for select to authenticated using (user_id = auth.uid() or public.is_staff());

drop policy if exists categories_read on public.categories;
create policy categories_read on public.categories for select to anon, authenticated using (true);
drop policy if exists categories_write on public.categories;
create policy categories_write on public.categories for all to authenticated using (public.is_staff()) with check (public.is_staff());

drop policy if exists items_read on public.items;
create policy items_read on public.items for select to anon, authenticated using (true);
drop policy if exists items_write on public.items;
create policy items_write on public.items for all to authenticated using (public.is_staff()) with check (public.is_staff());

drop policy if exists settings_read on public.settings;
create policy settings_read on public.settings for select to anon, authenticated using (true);
drop policy if exists settings_write on public.settings;
create policy settings_write on public.settings for update to authenticated using (public.is_staff()) with check (public.is_staff());

-- الطلبات: لا يقرؤها ولا يعدّلها إلا طاقم المطعم. العميل يُدخل طلبه عبر place_order فقط.
drop policy if exists orders_staff_read on public.orders;
create policy orders_staff_read on public.orders for select to authenticated using (public.is_staff());
drop policy if exists orders_staff_update on public.orders;
create policy orders_staff_update on public.orders for update to authenticated using (public.is_staff()) with check (public.is_staff());

grant usage on schema public to anon, authenticated;
grant select on public.categories, public.items, public.settings to anon, authenticated;
grant insert, update, delete on public.categories, public.items to authenticated;
grant update on public.settings to authenticated;
grant select, update on public.orders to authenticated;
grant select on public.staff to authenticated;

-- ---------- إنشاء الطلب (يحسب الأسعار من قاعدة البيانات، لا من جهاز العميل) ----------
create or replace function public.place_order(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s        public.settings;
  o        public.orders;
  r        record;
  v_type   text := p->>'type';
  v_lines  jsonb := '[]'::jsonb;
  v_sub    int := 0;
  v_fee    int := 0;
  v_count  int;
begin
  select * into s from public.settings where id = 1;
  if not s.accepting_orders then raise exception 'CLOSED'; end if;
  if v_type is null or v_type not in ('delivery','pickup','dinein') then raise exception 'BAD_TYPE'; end if;
  if length(trim(coalesce(p->>'name',''))) < 2
     or length(regexp_replace(coalesce(p->>'phone',''), '\D', '', 'g')) < 7 then
    raise exception 'BAD_CUSTOMER';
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
    left(trim(p->>'phone'), 30),
    left(trim(coalesce(p->>'address','')), 200),
    left(trim(coalesce(p->>'room','')), 20),
    left(trim(coalesce(p->>'table_no','')), 20),
    left(trim(coalesce(p->>'notes','')), 500),
    v_lines, v_sub, v_fee, v_sub + v_fee
  )
  returning * into o;

  return jsonb_build_object('order_no', o.order_no, 'token', o.track_token, 'total', o.total);
end;
$$;

-- متابعة العميل لحالة طلبه برمز سري خاص بطلبه فقط
create or replace function public.track_order(p_token uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('order_no', order_no, 'status', status, 'total', total, 'created_at', created_at)
  from public.orders where track_token = p_token;
$$;

revoke all on function public.place_order(jsonb), public.track_order(uuid), public.claim_first_admin(), public.is_staff() from public;
grant execute on function public.place_order(jsonb), public.track_order(uuid) to anon, authenticated;
grant execute on function public.claim_first_admin(), public.is_staff() to authenticated;
grant execute on function public.is_staff() to anon;

-- ---------- التحديث الفوري لشاشة الطلبات ----------
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'orders') then
    alter publication supabase_realtime add table public.orders;
  end if;
end $$;

-- ---------- تخزين صور الأصناف ----------
insert into storage.buckets (id, name, public) values ('menu', 'menu', true) on conflict (id) do nothing;
drop policy if exists menu_public_read on storage.objects;
create policy menu_public_read on storage.objects for select to anon, authenticated using (bucket_id = 'menu');
drop policy if exists menu_staff_insert on storage.objects;
create policy menu_staff_insert on storage.objects for insert to authenticated with check (bucket_id = 'menu' and public.is_staff());
drop policy if exists menu_staff_update on storage.objects;
create policy menu_staff_update on storage.objects for update to authenticated using (bucket_id = 'menu' and public.is_staff());
drop policy if exists menu_staff_delete on storage.objects;
create policy menu_staff_delete on storage.objects for delete to authenticated using (bucket_id = 'menu' and public.is_staff());

-- ---------- المنيو الابتدائي (لا يستبدل ما عدّلته من لوحة التحكم) ----------
insert into public.categories (id, name, art, banner, sort) values
  ('kabsa', 'الكبسات', 'rice', 'images/k-1.jpg', 10),
  ('biryani', 'البرياني', 'rice', 'images/b-3.jpg', 20),
  ('special', 'المندي والمقلوبة', 'rice', 'images/s-5.jpg', 30),
  ('mutabbaq', 'المطبق والموش', 'rice', 'images/t-6.jpg', 40),
  ('grills', 'المشويات', 'grill', 'images/g-mixed.jpg', 50),
  ('oven', 'الفرن والتشريب', 'pot', 'images/o-chicken.jpg', 60),
  ('pasta', 'المعكرونة والسباكتي', 'bowl', 'images/p-2.jpg', 70),
  ('marag', 'المرق والكاري', 'pot', 'images/m-6.jpg', 80),
  ('soups', 'الشوربات', 'bowl', 'images/u-3.jpg', 90),
  ('salads', 'السلطات الشامية', 'bowl', 'images/l-1.jpg', 100),
  ('hamsat', 'الحمسات', 'pot', 'images/h-2.jpg', 110),
  ('breakfast', 'الفطور الشامي', 'egg', 'images/f-2.jpg', 120)
on conflict (id) do nothing;

insert into public.items (id, category_id, name, en, price, img, sort) values
  ('ka1', 'kabsa', 'كبسة لحم', 'Mutton Kabsa', 450, 'images/k-1.jpg', 10),
  ('ka2', 'kabsa', 'كبسة دجاج', 'Chicken Kabsa', 300, 'images/k-2.jpg', 20),
  ('ka3', 'kabsa', 'كبسة ربيان', 'Shrimp Kabsa', 350, 'images/k-4.jpg', 30),
  ('ka4', 'kabsa', 'كبسة سمك هامور', 'Hamour Fish Kabsa', 600, 'images/k-5.jpg', 40),
  ('ka5', 'kabsa', 'كبسة سمك زبيدي', 'Zubaidi Fish Kabsa', 600, null, 50),
  ('ka6', 'kabsa', 'كبسة شعري', 'Shari Fish Kabsa', 500, null, 60),
  ('ka7', 'kabsa', 'كبسة سي فود', 'Seafood Kabsa', null, null, 70),
  ('ka8', 'kabsa', 'كبسة سادة', 'Plain Yellow Rice', 100, null, 80),
  ('ka9', 'kabsa', 'كبسة كنعت', 'Kanaad Fish Kabsa', 500, null, 90),
  ('bi1', 'biryani', 'برياني لحم', 'Mutton Biryani', 500, 'images/b-1.jpg', 10),
  ('bi2', 'biryani', 'برياني دجاج', 'Chicken Biryani', 300, 'images/b-2.jpg', 20),
  ('bi3', 'biryani', 'برياني ربيان', 'Shrimp Biryani', 350, 'images/b-3.jpg', 30),
  ('bi4', 'biryani', 'برياني هامور', 'Hamour Fish Biryani', 600, null, 40),
  ('bi5', 'biryani', 'برياني شعري', 'Shari Fish Biryani', 500, null, 50),
  ('bi6', 'biryani', 'برياني زبيدي', 'Zubaidi Fish Biryani', 600, 'images/b-4.jpg', 60),
  ('bi7', 'biryani', 'برياني سي فود', 'Seafood Biryani', null, null, 70),
  ('bi8', 'biryani', 'برياني سادة', 'Plain Biryani Rice', 100, 'images/b-5.jpg', 80),
  ('bi9', 'biryani', 'برياني كنعت', 'Kanaad Fish Biryani', 500, null, 90),
  ('sp1', 'special', 'مندي لحم', 'Mutton Mandi', 500, 'images/s-4.jpg', 10),
  ('sp2', 'special', 'مندي دجاج', 'Chicken Mandi', 300, 'images/s-3.jpg', 20),
  ('sp3', 'special', 'مندي ربيان', 'Shrimp Mandi', 350, null, 30),
  ('sp4', 'special', 'مندي سمك', 'Fish Mandi', 600, null, 40),
  ('sp5', 'special', 'مدفون لحم', 'Mutton Madfoon', 500, null, 50),
  ('sp6', 'special', 'مقلوبة دجاج', 'Chicken Maqluba', 300, 'images/s-1.jpg', 60),
  ('sp7', 'special', 'مقلوبة لحم', 'Mutton Maqluba', 500, 'images/s-2.jpg', 70),
  ('sp8', 'special', 'مقلوبة ربيان', 'Shrimp Maqluba', 350, null, 80),
  ('sp9', 'special', 'مقلوبة كنعت', 'Kanaad Fish Maqluba', 500, null, 90),
  ('sp10', 'special', 'منسف أردني لحم', 'Jordanian Mansaf – Mutton', 500, 'images/s-5.jpg', 100),
  ('sp11', 'special', 'منسف أردني دجاج', 'Jordanian Mansaf – Chicken', 300, null, 110),
  ('sp12', 'special', 'موش كنعت', 'Mawash Rice & Kanaad Fish', 500, null, 120),
  ('mu1', 'mutabbaq', 'مطبق زبيدي', 'Mutabbaq Zubaidi Fish', null, 'images/t-3.jpg', 10),
  ('mu2', 'mutabbaq', 'مطبق هامور', 'Mutabbaq Hamour Fish', null, null, 20),
  ('mu3', 'mutabbaq', 'مطبق شعري', 'Mutabbaq Shari Fish', null, null, 30),
  ('mu4', 'mutabbaq', 'مطبق ربيان', 'Mutabbaq Shrimp', null, null, 40),
  ('mu5', 'mutabbaq', 'مطبق دجاج', 'Mutabbaq Chicken', null, 'images/t-2.jpg', 50),
  ('mu6', 'mutabbaq', 'مطبق كنعت', 'Mutabbaq Kanaad Fish', null, null, 60),
  ('mu7', 'mutabbaq', 'مطبق لحم', 'Mutabbaq Mutton', null, 'images/t-1.jpg', 70),
  ('mu8', 'mutabbaq', 'موش لحم', 'Mawash Rice & Mutton', null, 'images/t-5.jpg', 80),
  ('mu9', 'mutabbaq', 'موش ربيان', 'Mawash Rice & Shrimp', null, null, 90),
  ('mu10', 'mutabbaq', 'موش دجاج', 'Mawash Rice & Chicken', null, null, 100),
  ('mu11', 'mutabbaq', 'موش سمك زبيدي / هامور', 'Mawash Rice & Fish', null, 'images/t-6.jpg', 110),
  ('mu12', 'mutabbaq', 'موش شعري', 'Mawash Rice & Shari Fish', null, null, 120),
  ('gr1', 'grills', 'مشكل مشوي', 'Mixed Grill', 400, 'images/g-mixed.jpg', 10),
  ('gr2', 'grills', 'كباب عراقي', 'Iraqi Kebab', 250, 'images/g-kebab.jpg', 20),
  ('gr3', 'grills', 'تكة مشوي', 'Grilled Tikka', 250, 'images/g-tikka.jpg', 30),
  ('gr4', 'grills', 'تكه مشوي بالروب', 'Yogurt Tikka', null, null, 40),
  ('gr5', 'grills', 'شيش طاووق', 'Shish Tawook', 200, null, 50),
  ('gr6', 'grills', 'دجاج مشوي', 'Grilled Chicken', 250, null, 60),
  ('gr7', 'grills', 'عرايس لحم', 'Arayes – Meat', 250, 'images/g-arayes.jpg', 70),
  ('gr8', 'grills', 'عرايس جبن', 'Arayes – Cheese', 250, null, 80),
  ('gr9', 'grills', 'ريش مشوي', 'Grilled Lamb Ribs', null, null, 90),
  ('gr10', 'grills', 'لحم قوزي مشوي بعظمه', 'Grilled Lamb on the Bone', null, null, 100),
  ('gr11', 'grills', 'كبدة مشوي', 'Grilled Lamb Liver', 200, null, 110),
  ('gr12', 'grills', 'كلاوي مشوي', 'Grilled Kidney', 200, null, 120),
  ('gr13', 'grills', 'قلوب مشوي', 'Grilled Lamb Heart', 200, null, 130),
  ('gr14', 'grills', 'سمك هامور مشوي', 'Grilled Hamour Fish', 500, 'images/g-fish.jpg', 140),
  ('gr15', 'grills', 'سمك شعري مشوي', 'Grilled Shari Fish', 450, null, 150),
  ('gr16', 'grills', 'ربيان مشوي', 'Grilled Shrimp', 250, null, 160),
  ('ov1', 'oven', 'لحم بالفرن مع البطاط', 'Oven Mutton with Potato', 400, 'images/o-meat.jpg', 10),
  ('ov2', 'oven', 'دجاج بالفرن مع البطاط', 'Oven Chicken with Potato', 250, 'images/o-chicken.jpg', 20),
  ('ov3', 'oven', 'كفته بالفرن مع البطاط', 'Oven Kofta with Potato', null, 'images/o-kofta.jpg', 30),
  ('ov4', 'oven', 'تشريبة لحم', 'Tashreeb – Mutton', 450, null, 40),
  ('ov5', 'oven', 'تشريبة دجاج', 'Tashreeb – Chicken', 300, 'images/o-tashreeb.jpg', 50),
  ('pa1', 'pasta', 'معكرونة باللحم', 'Macaroni with Beef', 250, 'images/o-macaroni.jpg', 10),
  ('pa2', 'pasta', 'معكرونة بالدجاج', 'Macaroni with Chicken', 200, null, 20),
  ('pa3', 'pasta', 'معكرونة بالربيان', 'Macaroni with Shrimp', 250, 'images/p-1.jpg', 30),
  ('pa4', 'pasta', 'معكرونة سادة', 'Plain Macaroni', 150, null, 40),
  ('pa5', 'pasta', 'معكرونة بشاميل', 'Béchamel Macaroni', 180, null, 50),
  ('pa6', 'pasta', 'سباكتي لحم', 'Spaghetti with Beef', 250, null, 60),
  ('pa7', 'pasta', 'سباكتي دجاج', 'Spaghetti with Chicken', 200, null, 70),
  ('pa8', 'pasta', 'سباكتي ربيان', 'Spaghetti with Shrimp', 250, 'images/p-2.jpg', 80),
  ('pa9', 'pasta', 'سباكتي طماط', 'Spaghetti with Tomato', 150, null, 90),
  ('ma1', 'marag', 'مرق خضار', 'Vegetable Stew', 100, 'images/m-1.jpg', 10),
  ('ma2', 'marag', 'مرق بامية', 'Okra Stew', 60, 'images/m-2.jpg', 20),
  ('ma3', 'marag', 'مرق بطاط', 'Potato Stew', 60, null, 30),
  ('ma4', 'marag', 'مرق باذنجان', 'Eggplant Stew', null, 'images/m-3.jpg', 40),
  ('ma5', 'marag', 'مرق دقوس', 'Daqoos Tomato Sauce', 60, 'images/m-5.jpg', 50),
  ('ma6', 'marag', 'مرق لحم بالبامية أو البطاط', 'Mutton Stew with Okra or Potato', 350, 'images/m-4.jpg', 60),
  ('ma7', 'marag', 'مرق دجاج بالبامية أو البطاط', 'Chicken Stew with Okra or Potato', 200, null, 70),
  ('ma8', 'marag', 'مرق ربيان', 'Shrimp Stew', 250, null, 80),
  ('ma9', 'marag', 'مرق سمك هامور', 'Hamour Fish Stew', 500, null, 90),
  ('ma10', 'marag', 'مرق سمك شعري', 'Shari Fish Stew', 400, null, 100),
  ('ma11', 'marag', 'كاري لحم', 'Mutton Curry', 350, null, 110),
  ('ma12', 'marag', 'كاري دجاج', 'Chicken Curry', 200, 'images/m-7.jpg', 120),
  ('ma13', 'marag', 'كاري ربيان', 'Shrimp Curry', 250, 'images/m-6.jpg', 130),
  ('so1', 'soups', 'شوربة عدس', 'Lentil Soup', 100, 'images/u-1.jpg', 10),
  ('so2', 'soups', 'شوربة دجاج', 'Chicken Soup', 100, null, 20),
  ('so3', 'soups', 'شوربة دجاج بالذرة', 'Chicken Corn Soup', 100, null, 30),
  ('so4', 'soups', 'شوربة ربيان', 'Shrimp Soup', 200, 'images/u-2.jpg', 40),
  ('so5', 'soups', 'شوربة ربيان بالذرة', 'Shrimp Corn Soup', 200, null, 50),
  ('so6', 'soups', 'شوربة فطر', 'Mushroom Soup', 100, 'images/u-3.jpg', 60),
  ('so7', 'soups', 'شوربة خضار', 'Vegetable Soup', 100, 'images/u-4.jpg', 70),
  ('so8', 'soups', 'شوربة ذرة', 'Corn Soup', 100, null, 80),
  ('so9', 'soups', 'شوربة لحم', 'Mutton Soup', 150, null, 90),
  ('so10', 'soups', 'طم يم كون', 'Tom Yum (Chicken)', 150, null, 100),
  ('so11', 'soups', 'طم يم سي فود', 'Tom Yum (Seafood)', 200, null, 110),
  ('so12', 'soups', 'شوربة كوارع', 'Kawaree Soup', 150, null, 120),
  ('so13', 'soups', 'شوربة طماط', 'Tomato Soup', 100, null, 130),
  ('so14', 'soups', 'شوربة شعيرية ماجي', 'Noodle Soup', null, 'images/u-5.jpg', 140),
  ('sa1', 'salads', 'سلطة عربية خضراء', 'Arabic Green Salad', 120, 'images/l-1.jpg', 10),
  ('sa2', 'salads', 'سلطة بالجبن', 'Cheese Salad', 120, null, 20),
  ('sa3', 'salads', 'سلطة روب', 'Yogurt Salad', 120, null, 30),
  ('sa4', 'salads', 'سلطة تونا', 'Tuna Salad', 150, null, 40),
  ('sa5', 'salads', 'سلطة ربيان', 'Shrimp Salad', 200, null, 50),
  ('sa6', 'salads', 'سلطة مايونيز', 'Mayonnaise Salad', 120, null, 60),
  ('sa7', 'salads', 'سلطة جرجير', 'Arugula Salad', 120, 'images/l-3.jpg', 70),
  ('sa8', 'salads', 'فتوش', 'Fattoush', 120, 'images/l-2.jpg', 80),
  ('sa9', 'salads', 'تبولة', 'Tabbouleh', null, null, 90),
  ('sa10', 'salads', 'روب خيار', 'Cucumber Yogurt', 60, 'images/l-4.jpg', 100),
  ('sa11', 'salads', 'روب سادة', 'Plain Yogurt', 60, 'images/l-5.jpg', 110),
  ('ha1', 'hamsat', 'حميسة الطماط بالبصل', 'Tomato & Onion Fry', 100, 'images/h-1.jpg', 10),
  ('ha2', 'hamsat', 'حميسة كبدة', 'Liver Fry', 160, 'images/h-2.jpg', 20),
  ('ha3', 'hamsat', 'حميسة كلاوي', 'Kidney Fry', 160, null, 30),
  ('ha4', 'hamsat', 'حميسة قلوب', 'Heart Fry', 160, null, 40),
  ('ha5', 'hamsat', 'حميسة كبدة قلوب كلاوي', 'Liver, Heart & Kidney Fry', 160, 'images/h-4.jpg', 50),
  ('ha6', 'hamsat', 'حميسة لحم', 'Mutton Fry', 160, null, 60),
  ('ha7', 'hamsat', 'حميسة دجاج', 'Chicken Fry', 140, 'images/h-3.jpg', 70),
  ('ha8', 'hamsat', 'حميسة ربيان', 'Shrimp Fry', 250, 'images/h-5.jpg', 80),
  ('ha9', 'hamsat', 'حميسة تونا', 'Tuna Fry', 150, 'images/h-6.jpg', 90),
  ('ha10', 'hamsat', 'حميسة فطر مشروم', 'Mushroom Fry', 120, null, 100),
  ('ha11', 'hamsat', 'قيمة', 'Qeema', 200, null, 110),
  ('ha12', 'hamsat', 'مسقعة', 'Musaqqa''a', 120, null, 120),
  ('ha13', 'hamsat', 'مشكل بطاط زهرة باذنجان', 'Mixed Fried Potato, Cauliflower & Eggplant', 200, null, 130),
  ('ha14', 'hamsat', 'ربيان بقسمات', 'Breaded Shrimp', 250, null, 140),
  ('ha15', 'hamsat', 'بطاط شيبس', 'French Fries', 100, null, 150),
  ('br1', 'breakfast', 'حمص سادة', 'Hummus', 100, 'images/f-2.jpg', 10),
  ('br2', 'breakfast', 'حمص بالفول', 'Hummus & Foul', 120, null, 20),
  ('br3', 'breakfast', 'حمص باللحم', 'Hummus with Mutton', 160, 'images/f-5.jpg', 30),
  ('br4', 'breakfast', 'حمص بالدجاج', 'Hummus with Chicken', 140, 'images/f-6.jpg', 40),
  ('br5', 'breakfast', 'فول', 'Foul', 100, 'images/f-3.jpg', 50),
  ('br6', 'breakfast', 'فلافل', 'Falafel', 100, 'images/f-4.jpg', 60),
  ('br7', 'breakfast', 'متبل', 'Mutabbal', null, null, 70),
  ('br8', 'breakfast', 'بابا غنوج', 'Baba Ghanoush', null, null, 80),
  ('br9', 'breakfast', 'شكشوكة', 'Shakshouka', 120, 'images/e-1.jpg', 90),
  ('br10', 'breakfast', 'بيض بالجبن', 'Eggs with Cheese', 120, null, 100),
  ('br11', 'breakfast', 'بيض مقلي اومليت', 'Omelette', 100, 'images/e-4.jpg', 110),
  ('br12', 'breakfast', 'بيض عيون', 'Fried Eggs', 100, 'images/e-3.jpg', 120),
  ('br13', 'breakfast', 'بيض بالفطر', 'Eggs with Mushroom', 120, null, 130),
  ('br14', 'breakfast', 'بيض مفيوح', 'Boiled Eggs', 100, 'images/e-2.jpg', 140),
  ('br15', 'breakfast', 'عجة سورية', 'Syrian Omelette', 120, null, 150),
  ('br16', 'breakfast', 'لبنة بالطماط', 'Labneh with Tomato', null, 'images/e-6.jpg', 160),
  ('br17', 'breakfast', 'لبنة بالزعتر', 'Labneh with Thyme', null, null, 170),
  ('br18', 'breakfast', 'جبن حلوم', 'Halloumi Cheese', 100, 'images/e-7.jpg', 180),
  ('br19', 'breakfast', 'جبن مالح مع طماط وزيتون', 'White Cheese with Tomato & Olives', 120, null, 190),
  ('br20', 'breakfast', 'جبن قلاص كرفت', 'Cream Cheese', 100, null, 200),
  ('br21', 'breakfast', 'قيمر وعسل', 'Geymar & Honey', 120, 'images/f-1.jpg', 210),
  ('br22', 'breakfast', 'مربى وزبدة', 'Jam & Butter', 120, null, 220),
  ('br23', 'breakfast', 'زيت وزعتر', 'Olive Oil & Zaatar', 60, null, 230),
  ('br24', 'breakfast', 'زيتون أسود وأخضر', 'Black & Green Olives', 60, null, 240)
on conflict (id) do nothing;

-- ---------- أسماء التصنيفات بالإنجليزي (للموقع بلغتين) ----------
alter table public.categories add column if not exists name_en text not null default '';
update public.categories c set name_en = v.en from (values
  ('kabsa', 'Kabsa'),
  ('biryani', 'Biryani'),
  ('special', 'Mandi & Maqluba'),
  ('mutabbaq', 'Mutabbaq & Mawash'),
  ('grills', 'Grills'),
  ('oven', 'Oven & Tashreeb'),
  ('pasta', 'Pasta'),
  ('marag', 'Stews & Curry'),
  ('soups', 'Soups'),
  ('salads', 'Salads'),
  ('hamsat', 'Stir-fries'),
  ('breakfast', 'Breakfast')
) as v(id, en) where c.id = v.id and c.name_en = '';
-- ============================================================
--  المرحلة 3: أدوار الموظفين + حسابات المطعم (آمن لإعادة التشغيل)
-- ============================================================

-- ---------- الموظفون وأدوارهم ----------
alter table public.staff add column if not exists role     text    not null default 'admin';
alter table public.staff add column if not exists name     text    not null default '';
alter table public.staff add column if not exists username text    not null default '';
alter table public.staff add column if not exists active   boolean not null default true;
alter table public.staff add column if not exists can_reports boolean not null default false;
alter table public.staff drop constraint if exists staff_role_check;
alter table public.staff add constraint staff_role_check check (role in ('admin','reception','kitchen'));

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select role from public.staff where user_id = auth.uid() and active;
$$;

create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() is not null;
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin', false);
$$;

create or replace function public.can_reports()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' or can_reports from public.staff where user_id = auth.uid() and active), false);
$$;

-- المنيو والإعدادات: المدير فقط
drop policy if exists categories_write on public.categories;
create policy categories_write on public.categories for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists items_write on public.items;
create policy items_write on public.items for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists settings_write on public.settings;
create policy settings_write on public.settings for update to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists menu_staff_insert on storage.objects;
create policy menu_staff_insert on storage.objects for insert to authenticated with check (bucket_id = 'menu' and public.is_admin());
drop policy if exists menu_staff_update on storage.objects;
create policy menu_staff_update on storage.objects for update to authenticated using (bucket_id = 'menu' and public.is_admin());
drop policy if exists menu_staff_delete on storage.objects;
create policy menu_staff_delete on storage.objects for delete to authenticated using (bucket_id = 'menu' and public.is_admin());

-- جدول الموظفين: كل موظف يرى نفسه، والمدير يرى الجميع ويعدّل غيره فقط
drop policy if exists staff_read on public.staff;
create policy staff_read on public.staff for select to authenticated using (user_id = auth.uid() or public.is_admin());
drop policy if exists staff_admin_update on public.staff;
create policy staff_admin_update on public.staff for update to authenticated
  using (public.is_admin() and user_id <> auth.uid()) with check (public.is_admin());
grant update (role, name, active, can_reports) on public.staff to authenticated;

grant usage on schema public to service_role;
grant all on public.staff, public.categories, public.items, public.settings, public.orders to service_role;

-- الطلبات بأسعارها وبيانات العميل: للمدير والاستقبال/الكاشير فقط. المطبخ لا يقرأ جدول الطلبات مباشرة.
drop policy if exists orders_staff_read on public.orders;
create policy orders_staff_read on public.orders for select to authenticated using (public.my_role() in ('admin','reception'));
drop policy if exists orders_staff_update on public.orders;
create policy orders_staff_update on public.orders for update to authenticated
  using (public.my_role() in ('admin','reception')) with check (public.my_role() in ('admin','reception'));

-- شاشة المطبخ: الطلبات المطلوب إعدادها فقط، بدون أسعار ولا اسم العميل ولا جواله
create or replace function public.kitchen_orders()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if public.my_role() is null then raise exception 'FORBIDDEN'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'created_at', o.created_at, 'status', o.status,
      'type', o.type, 'table_no', o.table_no, 'notes', o.notes,
      'lines', (select jsonb_agg(jsonb_build_object('name', l->>'name', 'en', l->>'en', 'qty', (l->>'qty')::int)) from jsonb_array_elements(o.lines) l)
    ) order by o.created_at)
    from public.orders o where o.status = 'preparing'), '[]'::jsonb);
end;
$$;

create or replace function public.kitchen_ready(p_id uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if public.my_role() is null then raise exception 'FORBIDDEN'; end if;
  update public.orders set status = 'ready' where id = p_id and status = 'preparing';
  get diagnostics n = row_count;
  return n > 0;
end;
$$;

-- الطلبات: الموظف يغيّر الحالة فقط، وموظف المطبخ يحوّل "قيد التحضير" إلى "جاهز" فقط
create or replace function public.orders_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare r text;
begin
  if auth.uid() is null then return new; end if;
  r := public.my_role();
  if r is null then raise exception 'FORBIDDEN'; end if;
  if r = 'kitchen' and not (old.status = 'preparing' and new.status = 'ready') then
    raise exception 'KITCHEN_ONLY_READY';
  end if;
  new.id := old.id; new.order_no := old.order_no; new.track_token := old.track_token; new.created_at := old.created_at;
  new.type := old.type; new.customer_name := old.customer_name; new.phone := old.phone; new.address := old.address;
  new.room := old.room; new.table_no := old.table_no; new.notes := old.notes; new.lines := old.lines;
  new.subtotal := old.subtotal; new.delivery_fee := old.delivery_fee; new.total := old.total;
  return new;
end;
$$;
drop trigger if exists orders_guard on public.orders;
create trigger orders_guard before update on public.orders for each row execute function public.orders_guard();

-- ---------- حسابات المطعم (للمدير فقط، بتوقيت بتايا) ----------
create or replace function public.sales_report(p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare res jsonb;
begin
  if not public.can_reports() then raise exception 'FORBIDDEN'; end if;
  with o as (
    select *, (created_at at time zone 'Asia/Bangkok')::date as d
    from public.orders
    where (created_at at time zone 'Asia/Bangkok')::date between p_from and p_to
  ), ok as (
    select * from o where status <> 'cancelled'
  )
  select jsonb_build_object(
    'days', coalesce((
      select jsonb_agg(x order by x->>'day') from (
        select jsonb_build_object(
          'day', d,
          'orders',    count(*) filter (where status <> 'cancelled'),
          'sales',     coalesce(sum(total) filter (where status <> 'cancelled'), 0),
          'cancelled', count(*) filter (where status = 'cancelled')
        ) as x
        from o group by d
      ) t), '[]'::jsonb),
    'types', coalesce((
      select jsonb_object_agg(type, jsonb_build_object('orders', c, 'sales', s))
      from (select type, count(*) as c, sum(total) as s from ok group by type) t), '{}'::jsonb),
    'items', coalesce((
      select jsonb_agg(y) from (
        select jsonb_build_object(
          'name', l->>'name', 'en', l->>'en',
          'qty', sum((l->>'qty')::int),
          'sales', sum((l->>'qty')::int * (l->>'price')::int)
        ) as y
        from ok, jsonb_array_elements(ok.lines) l
        group by l->>'name', l->>'en'
        order by sum((l->>'qty')::int) desc
        limit 15
      ) t), '[]'::jsonb)
  ) into res;
  return res;
end;
$$;

revoke all on function public.sales_report(date, date), public.my_role(), public.is_admin(), public.can_reports(), public.kitchen_orders(), public.kitchen_ready(uuid) from public;
grant execute on function public.sales_report(date, date), public.my_role(), public.is_admin(), public.can_reports(), public.kitchen_orders(), public.kitchen_ready(uuid) to authenticated;
grant execute on function public.is_admin(), public.my_role() to anon;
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
