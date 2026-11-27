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
