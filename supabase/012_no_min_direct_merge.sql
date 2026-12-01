-- ============================================================
-- 012：拿掉 10 個工作天的限制；只填一天且當天已有確認的拍攝時直接併入
-- 可以重複執行
-- ============================================================

create or replace function public.check_cand_dates(v date[]) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if v is null or coalesce(array_length(v,1),0) = 0 then raise exception '請至少選 1 個拍攝日期'; end if;
  if array_length(v,1) > 3 then raise exception '候選日期最多 3 個'; end if;
end $$;

create or replace function public.create_booking(
  p_actor text, p_dates date[], p_hours numeric, p_product text, p_team text,
  p_role text, p_material_no text, p_title text, p_place text, p_start date,
  p_script text, p_note text, p_overtime_ok boolean default false
) returns public.bookings
language plpgsql security definer set search_path = public as $$
declare
  a actors; ex bookings; v_dates date[]; v_shoot text; v_cycle int; v_id text; v_yymm text;
  v_hours numeric := 0; d date; n_ok int := 0; r bookings; v_status text := '待確認';
begin
  if my_role() not in ('agency','admin') then raise exception '只有大廣帳號可以預約'; end if;
  perform pg_advisory_xact_lock(hashtext('casting-booking'));
  v_dates := norm_dates(p_dates);
  perform check_cand_dates(v_dates);

  select * into a from actors where id = p_actor;
  if not found then raise exception '找不到這位演員'; end if;
  if a.status <> '可接案' or a.archived then raise exception '% 目前暫停接案', a.name; end if;

  if p_role = 'KOC' then
    foreach d in array v_dates loop if koc_conflict(p_actor, p_product, d) is null then n_ok := n_ok + 1; end if; end loop;
    if n_ok = 0 then
      raise exception '% 已幫 % 拍 KOC，合約期間內不能再幫 % 拍 KOC，可以改成情境演員', a.name, koc_conflict(p_actor, p_product, v_dates[1]), p_product;
    end if;
  end if;

  -- 只填一天、當天這位演員已有確認的拍攝 → 直接併入（狀態跟著已確認）
  if array_length(v_dates,1) = 1 then
    select * into ex from bookings where actor_id = p_actor and shoot_date = v_dates[1] and status in ('已確認','已拍攝') limit 1;
    if ex.id is not null and is_invoiced(ex.cycle_no) then raise exception '這場所屬的期數已請款，無法再追加素材'; end if;
    if ex.id is not null then v_status := '已確認'; end if;
  end if;
  -- 否則：同一位演員、相同候選日、還沒確認 → 同一場
  if ex.id is null then
    select * into ex from bookings where actor_id = p_actor and status = '待確認' and cand_dates = v_dates limit 1;
  end if;
  if ex.id is not null then
    select coalesce(sum(hours),0) into v_hours from bookings where shoot_id = ex.shoot_id and status <> '已取消';
    if exists(select 1 from bookings where shoot_id = ex.shoot_id and status <> '已取消' and product = p_product and title = p_title) then
      raise exception '同一場拍攝已登記過「%」', p_title;
    end if;
  end if;
  if v_hours + p_hours > 6 and not p_overtime_ok then
    raise exception '這場加總 % 小時，超過當天上限 6 小時，請縮短時數或先和 Casting 確認超時', v_hours + p_hours;
  end if;

  v_yymm := to_char(v_dates[1], 'YYMM');
  if ex.id is not null then
    v_shoot := ex.shoot_id; v_cycle := ex.cycle_no;
  else
    v_cycle := open_cycle();
    select 'SH-' || v_yymm || '-' || lpad((coalesce(max(substring(shoot_id from '[0-9]+$')::int), 0) + 1)::text, 2, '0') into v_shoot
      from bookings where shoot_id like 'SH-' || v_yymm || '-%';
  end if;
  select 'BK-' || v_yymm || '-' || lpad((coalesce(max(substring(x from '[0-9]+$')::int), 0) + 1)::text, 2, '0') into v_id
    from (select id as x from bookings union all select id from deleted_bookings) ids
   where x like 'BK-' || v_yymm || '-%';

  insert into bookings (id, shoot_id, cycle_no, actor_id, status, locked_at, locked_by_name, shoot_date, cand_dates, hours, product, team, role_type, material_no, title,
                        place, booked_by_name, first_start, start_date, script, portrait_months, renew_days, web,
                        second_use, ai_use, comp_ingredient, comp_effect, shoot_fee, overtime_fee, nda, note)
  values (v_id, v_shoot, v_cycle, p_actor, v_status, case when v_status = '已確認' then now() end, case when v_status = '已確認' then ex.locked_by_name end, v_dates[1], v_dates, p_hours, p_product, p_team, p_role, p_material_no, p_title,
          p_place, (select coalesce(display_name, email) from profiles where id = auth.uid()),
          coalesce((select min(start_date) from bookings where actor_id = p_actor and product = p_product and status <> '已取消' and start_date is not null), p_start),
          p_start, p_script, a.portrait_months, a.renew_days, a.web,
          a.second_use, a.ai_use, a.comp_ingredient, a.comp_effect,
          coalesce(ex.shoot_fee, a.shoot_fee), coalesce(ex.overtime_fee, a.overtime_fee), a.nda, p_note)
  returning * into r;
  perform log_status(r.id, null, v_status);
  return r;
end $$;

create or replace function public.set_candidates(p_ids text[], p_dates date[], p_overtime_ok boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_dates date[]; v_actor text; v_n int; v_nact int; v_src text; v_nsrc int; v_srccyc int;
  ex bookings; v_shoot text; v_cycle int; v_total numeric; v_yymm text; x record; n_ok int; d date; v_status text := '待確認';
begin
  if my_role() not in ('agency','admin') then raise exception '只有大廣帳號可以改期'; end if;
  perform pg_advisory_xact_lock(hashtext('casting-booking'));
  v_dates := norm_dates(p_dates);
  perform check_cand_dates(v_dates);

  select count(*), count(distinct actor_id), min(actor_id), count(distinct shoot_id), min(shoot_id), min(cycle_no)
    into v_n, v_nact, v_actor, v_nsrc, v_src, v_srccyc from bookings where id = any(p_ids);
  if v_n = 0 or v_n <> coalesce(array_length(p_ids,1),0) then raise exception '找不到要改期的預約'; end if;
  if v_nact > 1 then raise exception '一次只能改同一位演員的預約'; end if;
  if exists(select 1 from bookings where id = any(p_ids) and (status not in ('待確認','已確認') or is_invoiced(cycle_no))) then
    raise exception '已拍攝、已取消或已請款的素材不能改期';
  end if;

  for x in select * from bookings where id = any(p_ids) and role_type = 'KOC' loop
    n_ok := 0;
    foreach d in array v_dates loop if koc_conflict(x.actor_id, x.product, d, x.id) is null then n_ok := n_ok + 1; end if; end loop;
    if n_ok = 0 then raise exception '「%」是 KOC，這些日期這位演員都已綁其他商品的 KOC', x.title; end if;
  end loop;

  if array_length(v_dates,1) = 1 then
    select * into ex from bookings
     where actor_id = v_actor and shoot_date = v_dates[1] and status in ('已確認','已拍攝') and not (id = any(p_ids)) limit 1;
    if ex.id is not null and is_invoiced(ex.cycle_no) then raise exception '那天的拍攝所屬期數已請款，無法併入'; end if;
    if ex.id is not null then v_status := '已確認'; end if;
  end if;
  if ex.id is null then
    select * into ex from bookings
     where actor_id = v_actor and status = '待確認' and cand_dates = v_dates and not (id = any(p_ids)) limit 1;
  end if;
  if ex.id is not null then
    v_shoot := ex.shoot_id; v_cycle := ex.cycle_no;                          -- 併入相同候選日的那一場
  elsif v_nsrc = 1 and not exists(select 1 from bookings where shoot_id = v_src and status <> '已取消' and not (id = any(p_ids))) then
    v_shoot := v_src; v_cycle := v_srccyc;                                   -- 整場改期：編號與期數不變
  else
    v_yymm := to_char(v_dates[1], 'YYMM');                                   -- 拆出來自成一場
    select 'SH-' || v_yymm || '-' || lpad((coalesce(max(substring(shoot_id from '[0-9]+$')::int), 0) + 1)::text, 2, '0') into v_shoot
      from bookings where shoot_id like 'SH-' || v_yymm || '-%';
    v_cycle := case when is_invoiced(v_srccyc) or cycle_count(v_srccyc) >= 7 then open_cycle() else v_srccyc end;
  end if;

  select coalesce(sum(hours),0) into v_total from bookings
   where status <> '已取消' and (id = any(p_ids) or (ex.id is not null and shoot_id = ex.shoot_id));
  if v_total > 6 and not p_overtime_ok then raise exception '這場加總 % 小時，超過當天上限 6 小時', v_total; end if;

  for x in select id, status from bookings where id = any(p_ids) loop
    update bookings set cand_dates = v_dates, shoot_date = v_dates[1], status = v_status, shoot_id = v_shoot, cycle_no = v_cycle,
           locked_at = case when v_status = '已確認' then now() end, locked_by_name = case when v_status = '已確認' then ex.locked_by_name end
     where id = x.id;
    perform log_status(x.id, x.status, '改期・候選 ' || array_to_string(array(select to_char(z,'MM/DD') from unnest(v_dates) z), '/'));
  end loop;
end $$;
