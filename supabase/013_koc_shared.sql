-- ============================================================
-- 013：解除「同一位演員只能幫一個商品拍 KOC」的限制
-- （KOC 衝突檢查一律視為沒有衝突；可以重複執行）
-- ============================================================
create or replace function public.koc_conflict(p_actor text, p_product text, p_date date, p_exclude text default null)
returns text language sql stable security definer set search_path = public as $$
  select null::text
$$;
