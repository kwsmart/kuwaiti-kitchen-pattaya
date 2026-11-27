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
