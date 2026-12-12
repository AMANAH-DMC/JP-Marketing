-- JP Marketing: Distributor, Mobile Stockist, and Branch Operator role parity.
-- Activation-code role is authoritative. Member positions share the same dashboard,
-- rank, product-code, commission, and withdrawal functions. Admin/Front Desk remain separate.
-- Existing member, purchase, product-code, commission, and withdrawal rows are preserved.
begin;

create or replace function public.register_member_from_activation_code(
  p_activation_code text,
  p_full_name text,
  p_mobile_number text,
  p_sponsor_username text
)
returns table(
  member_id uuid,
  member_number text,
  assigned_role public.amanah_role,
  assigned_rank public.amanah_rank,
  sponsor_id uuid
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_code_role text;
  v_code_sponsor uuid;
  v_selected_sponsor uuid;
  v_registered record;
begin
  if auth.uid() is null then
    raise exception 'Authentication required' using errcode = '42501';
  end if;
  if nullif(trim(p_activation_code), '') is null then
    raise exception 'Admin-issued activation code is required' using errcode = '22023';
  end if;
  if nullif(trim(p_sponsor_username), '') is null then
    raise exception 'Sponsor username is required' using errcode = '22023';
  end if;

  select ac.assigned_role::text, ac.sponsor_id
    into v_code_role, v_code_sponsor
  from public.activation_codes ac
  where ac.code_hash = encode(extensions.digest(upper(trim(p_activation_code)), 'sha256'), 'hex')
    and ac.redeemed_at is null
    and ac.revoked_at is null
    and (ac.expires_at is null or ac.expires_at > now())
  for update;

  if v_code_role is null then
    raise exception 'Activation code is invalid, redeemed, revoked, or expired' using errcode = '22023';
  end if;
  if v_code_role not in ('distributor', 'mobile_stockist', 'branch_operator') then
    raise exception 'This activation code is not for a supported member position' using errcode = '22023';
  end if;

  select mp.id into v_selected_sponsor
  from public.member_login_usernames lu
  join public.member_profiles mp on mp.id = lu.user_id
  where lu.username = lower(trim(p_sponsor_username))
    and mp.account_status::text = 'active';

  if v_selected_sponsor is null then
    raise exception 'Sponsor username was not found or is not active' using errcode = '22023';
  end if;
  if v_code_sponsor is not null and v_code_sponsor <> v_selected_sponsor then
    raise exception 'Sponsor username does not match the sponsor assigned to this activation code' using errcode = '22023';
  end if;

  for v_registered in
    select * from public.register_member(p_activation_code, p_full_name, p_mobile_number)
  loop
    if v_code_sponsor is null then
      update public.member_profiles
        set sponsor_id = v_selected_sponsor
        where id = v_registered.member_id;
    end if;
    return query select v_registered.member_id, v_registered.member_number,
      v_registered.assigned_role, v_registered.assigned_rank,
      case when v_code_sponsor is null then v_selected_sponsor else v_code_sponsor end;
  end loop;
end;
$function$;

revoke all on function public.register_member_from_activation_code(text,text,text,text) from public, anon;
grant execute on function public.register_member_from_activation_code(text,text,text,text) to authenticated;

create or replace function public.amanah_evaluate_promotional_rank(p_member_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_member public.member_profiles%rowtype;
  v_window_end timestamptz;
  v_personal_pv numeric(14,2) := 0;
  v_group_pv numeric(14,2) := 0;
  v_jmo_at timestamptz;
  v_smo_at timestamptz;
  v_jmo_personal numeric(14,2) := 0;
  v_jmo_group numeric(14,2) := 0;
  v_smo_personal numeric(14,2) := 0;
  v_smo_group numeric(14,2) := 0;
begin
  select * into v_member
  from public.member_profiles
  where id = p_member_id and role::text in ('distributor', 'mobile_stockist', 'branch_operator');

  if not found then
    return;
  end if;

  v_window_end := v_member.created_at + interval '1 year';

  with recursive network as (
    select mp.id, mp.sponsor_id, array[mp.id] as path
    from public.member_profiles mp
    where mp.id = v_member.id
    union all
    select child.id, child.sponsor_id, parent.path || child.id
    from public.member_profiles child
    join network parent on child.sponsor_id = parent.id
    where not child.id = any(parent.path)
  ),
  purchase_events as (
    select
      p.created_at as event_at,
      p.member_id,
      sum(pi.unit_pv * pi.quantity)::numeric(14,2) as event_pv
    from public.purchases p
    join public.purchase_items pi on pi.purchase_id = p.id
    where p.purchase_status = 'paid'
      and p.created_at >= v_member.created_at
      and p.created_at < v_window_end
      and p.member_id in (select id from network)
    group by p.created_at, p.member_id
  ),
  events as (
    select
      pe.event_at,
      sum(pe.event_pv)::numeric(14,2) as group_delta,
      (sum(pe.event_pv) filter (where pe.member_id = v_member.id))::numeric(14,2) as personal_delta
    from purchase_events pe
    group by pe.event_at
  ),
  running as (
    select
      e.event_at,
      sum(coalesce(e.personal_delta, 0)) over (
        order by e.event_at rows between unbounded preceding and current row
      )::numeric(14,2) as personal_pv,
      sum(e.group_delta) over (
        order by e.event_at rows between unbounded preceding and current row
      )::numeric(14,2) as group_pv
    from events e
  )
  select
    coalesce(max(r.personal_pv), 0),
    coalesce(max(r.group_pv), 0),
    min(r.event_at) filter (where r.personal_pv >= 5000 and r.group_pv >= 20000),
    min(r.event_at) filter (where r.personal_pv >= 10000 and r.group_pv >= 100000),
    coalesce((array_agg(r.personal_pv order by r.event_at) filter (
      where r.personal_pv >= 5000 and r.group_pv >= 20000
    ))[1], 0),
    coalesce((array_agg(r.group_pv order by r.event_at) filter (
      where r.personal_pv >= 5000 and r.group_pv >= 20000
    ))[1], 0),
    coalesce((array_agg(r.personal_pv order by r.event_at) filter (
      where r.personal_pv >= 10000 and r.group_pv >= 100000
    ))[1], 0),
    coalesce((array_agg(r.group_pv order by r.event_at) filter (
      where r.personal_pv >= 10000 and r.group_pv >= 100000
    ))[1], 0)
  into
    v_personal_pv, v_group_pv, v_jmo_at, v_smo_at,
    v_jmo_personal, v_jmo_group, v_smo_personal, v_smo_group
  from running r;

  if v_jmo_at is not null then
    insert into public.member_promotional_rank_history (
      member_id, rank_name, qualified_at, accumulation_started_at, accumulation_ends_at,
      personal_pv_at_qualification, group_pv_at_qualification
    ) values (
      v_member.id, 'JMO', v_jmo_at, v_member.created_at, v_window_end,
      v_jmo_personal, v_jmo_group
    )
    on conflict (member_id, rank_name) do nothing;
  end if;

  if v_smo_at is not null then
    insert into public.member_promotional_rank_history (
      member_id, rank_name, qualified_at, accumulation_started_at, accumulation_ends_at,
      personal_pv_at_qualification, group_pv_at_qualification
    ) values (
      v_member.id, 'SMO', v_smo_at, v_member.created_at, v_window_end,
      v_smo_personal, v_smo_group
    )
    on conflict (member_id, rank_name) do nothing;
  end if;
end;
$$;

create or replace function public.get_distributor_rank_progress()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_member public.member_profiles%rowtype;
  v_window_end timestamptz;
  v_personal_pv numeric(14,2) := 0;
  v_group_pv numeric(14,2) := 0;
  v_jmo_at timestamptz;
  v_smo_at timestamptz;
  v_earned_rank text := 'Regular Member';
  v_jmo_record public.member_promotional_rank_history%rowtype;
  v_smo_record public.member_promotional_rank_history%rowtype;
begin
  select * into v_member
  from public.member_profiles
  where id = auth.uid()
    and role::text in ('distributor', 'mobile_stockist', 'branch_operator')
    and account_status = 'active';

  if not found then
    raise exception 'Active member access required' using errcode = '42501';
  end if;

  perform public.amanah_evaluate_promotional_rank(v_member.id);
  v_window_end := v_member.created_at + interval '1 year';

  with recursive network as (
    select mp.id, mp.sponsor_id, array[mp.id] as path
    from public.member_profiles mp
    where mp.id = v_member.id
    union all
    select child.id, child.sponsor_id, parent.path || child.id
    from public.member_profiles child
    join network parent on child.sponsor_id = parent.id
    where not child.id = any(parent.path)
  ),
  totals as (
    select
      p.member_id,
      sum(pi.unit_pv * pi.quantity)::numeric(14,2) as pv
    from public.purchases p
    join public.purchase_items pi on pi.purchase_id = p.id
    where p.purchase_status = 'paid'
      and p.created_at >= v_member.created_at
      and p.created_at < v_window_end
      and p.member_id in (select id from network)
    group by p.member_id
  )
  select
    coalesce(sum(t.pv) filter (where t.member_id = v_member.id), 0),
    coalesce(sum(t.pv), 0)
  into v_personal_pv, v_group_pv
  from totals t;

  select * into v_jmo_record
  from public.member_promotional_rank_history
  where member_id = v_member.id and rank_name = 'JMO';

  select * into v_smo_record
  from public.member_promotional_rank_history
  where member_id = v_member.id and rank_name = 'SMO';

  if found and v_smo_record.id is not null then
    v_earned_rank := 'SMO';
  elsif v_jmo_record.id is not null then
    v_earned_rank := 'JMO';
  end if;

  return jsonb_build_object(
    'registration_at', v_member.created_at,
    'accumulation_ends_at', v_window_end,
    'countdown_active', now() < v_window_end,
    'seconds_remaining', greatest(0, extract(epoch from (v_window_end - now())))::bigint,
    'personal_pv', v_personal_pv,
    'group_pv', v_group_pv,
    'earned_rank', v_earned_rank,
    'jmo', jsonb_build_object(
      'personal_target', 5000,
      'group_target', 20000,
      'personal_progress', least(100, round(v_personal_pv / 5000 * 100, 2)),
      'group_progress', least(100, round(v_group_pv / 20000 * 100, 2)),
      'qualified', v_jmo_record.id is not null,
      'qualified_at', v_jmo_record.qualified_at,
      'additional_rate', 0.013
    ),
    'smo', jsonb_build_object(
      'personal_target', 10000,
      'group_target', 100000,
      'personal_progress', least(100, round(v_personal_pv / 10000 * 100, 2)),
      'group_progress', least(100, round(v_group_pv / 100000 * 100, 2)),
      'qualified', v_smo_record.id is not null,
      'qualified_at', v_smo_record.qualified_at,
      'additional_rate', 0.013
    ),
    'pv_includes_bundles', true,
    'qualification_window', 'First year from registration; only paid purchase PV within this window counts.',
    'rank_permanence', 'Once qualified, JMO or SMO rank is permanent.'
  );
end;
$$;

create or replace function public.redeem_product_code(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_member public.member_profiles%rowtype;
  v_code public.product_codes%rowtype;
  v_product_id uuid;
  v_purchase_id uuid;
  v_reference text;
begin
  select * into v_member from public.member_profiles
  where id = auth.uid()
    and role::text in ('distributor', 'mobile_stockist', 'branch_operator')
    and account_status = 'active';
  if not found then
    raise exception 'Active member access required' using errcode = '42501';
  end if;

  if p_code is null or length(trim(p_code)) < 9 or length(trim(p_code)) > 20 then
    raise exception 'Enter a valid product code';
  end if;

  select * into v_code from public.product_codes
  where code_hash = encode(extensions.digest(upper(trim(p_code)), 'sha256'), 'hex')
  for update;

  if not found then
    raise exception 'Product code is invalid';
  end if;
  if v_code.status <> 'issued' then
    raise exception 'Product code has already been redeemed or voided';
  end if;

  select id into v_product_id from public.products
  where lower(product_name) = lower(v_code.product_name) and is_active = true
  order by created_at asc limit 1;
  if v_product_id is null then
    raise exception 'The linked product is not active in the product catalog';
  end if;

  v_purchase_id := gen_random_uuid();
  v_reference := 'PC-' || replace(v_purchase_id::text, '-', '');

  insert into public.purchases (
    id, purchase_reference, member_id, purchase_status, total_amount, total_pv, created_at
  ) values (
    v_purchase_id, v_reference, v_member.id, 'paid', 0, v_code.product_pv, now()
  );

  insert into public.purchase_items (
    purchase_id, product_id, quantity, unit_price, unit_pv, unilevel_eligible, created_at
  ) values (
    v_purchase_id, v_product_id, 1, 0, v_code.product_pv, v_code.commissionable, now()
  );

  update public.product_codes
  set status = 'redeemed', redeemed_by = v_member.id,
      redeemed_at = now(), purchase_id = v_purchase_id
  where id = v_code.id and status = 'issued';

  if not found then
    raise exception 'Product code was redeemed by another request';
  end if;

  insert into public.product_code_redemptions (
    product_code_id, purchaser_id, purchase_id, product_code,
    product_name, product_pv, commissionable
  ) values (
    v_code.id, v_member.id, v_purchase_id, v_code.product_code,
    v_code.product_name, v_code.product_pv, v_code.commissionable
  );

  return jsonb_build_object(
    'success', true, 'product_name', v_code.product_name,
    'product_pv', v_code.product_pv, 'purchase_reference', v_reference,
    'commissionable', v_code.commissionable,
    'message', 'Product code redeemed and PV credited successfully.'
  );
end;
$$;

create or replace function public.jp_create_distributor_leadership_bonus()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_package_amount numeric(12,2);
  v_month_start timestamptz :=
    date_trunc('month', now() at time zone 'Asia/Manila') at time zone 'Asia/Manila';
  v_buyer_role text;
begin
  v_package_amount := case new.product_code
    when 'distributor_bundle' then 1250.00
    when 'mobile_stockist_bundle' then 7890.00
    else null
  end;

  if v_package_amount is null then
    return new;
  end if;

  select mp.role::text into v_buyer_role
  from public.member_profiles mp
  where mp.id = new.purchaser_id
    and mp.account_status = 'active';

  -- Only active Distributor, Mobile Stockist, and Branch Operator buyers qualify.
  if v_buyer_role is null or v_buyer_role not in ('distributor', 'mobile_stockist', 'branch_operator') then
    return new;
  end if;

  with recursive uplines as (
    select mp.id, mp.sponsor_id, mp.role, mp.account_status,
      1 as level_number, array[new.purchaser_id, mp.id]::uuid[] as path
    from public.member_profiles buyer
    join public.member_profiles mp on mp.id = buyer.sponsor_id
    where buyer.id = new.purchaser_id

    union all

    select parent.id, parent.sponsor_id, parent.role, parent.account_status,
      child.level_number + 1, child.path || parent.id
    from uplines child
    join public.member_profiles parent on parent.id = child.sponsor_id
    where child.level_number < 10
      and not parent.id = any(child.path)
  ),
  eligible_uplines as (
    select u.id, u.level_number
    from uplines u
    where u.role::text in ('distributor', 'mobile_stockist', 'branch_operator')
      and u.account_status = 'active'
      and exists (
        select 1
        from public.purchases p
        join public.purchase_items pi on pi.purchase_id = p.id
        where p.member_id = u.id
          and p.purchase_status = 'paid'
          and p.created_at >= v_month_start
          and pi.unilevel_eligible = true
          and not exists (
            select 1
            from public.product_code_redemptions bundle_redemption
            where bundle_redemption.purchase_id = p.id
              and bundle_redemption.product_code in ('distributor_bundle', 'mobile_stockist_bundle')
          )
      )
  )
  insert into public.jp_distributor_leadership_bonus_ledger (
    purchase_id, buyer_member_id, upline_member_id, level_number,
    package_code, package_amount, bonus_rate, bonus_amount
  )
  select
    new.purchase_id, new.purchaser_id, eu.id, eu.level_number,
    new.product_code, v_package_amount, 0.0160,
    round(v_package_amount * 0.0160, 2)
  from eligible_uplines eu
  on conflict (purchase_id, level_number) do nothing;

  return new;
end;
$$;

create or replace function public.get_member_commission_summary()
returns table (
  unilevel_approved numeric,
  positional_approved numeric,
  leadership_approved numeric,
  already_claimed numeric,
  available_commission numeric,
  withdrawal_threshold numeric,
  eligible_to_withdraw boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_member_id uuid := auth.uid();
  v_role text;
  v_unilevel numeric := 0;
  v_positional numeric := 0;
  v_leadership numeric := 0;
  v_claimed numeric := 0;
  v_available numeric := 0;
begin
  if v_member_id is null then
    raise exception 'Authentication required';
  end if;

  select mp.role::text into v_role
  from public.member_profiles mp
  where mp.id = v_member_id and mp.account_status = 'active';

  if not found or v_role not in ('distributor', 'manager', 'mobile_stockist', 'branch_operator') then
    raise exception 'An active Distributor or Manager account is required';
  end if;

  select coalesce(sum(cl.commission_amount), 0)
    into v_unilevel
  from public.commission_ledger cl
  where cl.earner_id = v_member_id and cl.status = 'approved';

  select coalesce(sum(pcl.commission_amount), 0)
    into v_positional
  from public.positional_commission_ledger pcl
  where pcl.earner_id = v_member_id and pcl.status = 'approved';

  select coalesce(sum(jl.bonus_amount), 0)
    into v_leadership
  from public.jp_distributor_leadership_bonus_ledger jl
  where jl.upline_member_id = v_member_id and jl.status = 'approved';

  select coalesce(sum(wr.requested_amount), 0)
    into v_claimed
  from public.withdrawal_requests wr
  where wr.member_id = v_member_id
    and wr.status in ('pending', 'approved', 'paid');

  v_available := greatest(v_unilevel + v_positional + v_leadership - v_claimed, 0);

  return query select
    v_unilevel, v_positional, v_leadership, v_claimed, v_available,
    300::numeric, v_available >= 300;
end;
$$;

create or replace function public.request_commission_withdrawal(p_amount numeric)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_member_id uuid := auth.uid();
  v_role text;
  v_unilevel numeric := 0;
  v_positional numeric := 0;
  v_leadership numeric := 0;
  v_claimed numeric := 0;
  v_available numeric := 0;
  v_request_id uuid;
begin
  if v_member_id is null then
    raise exception 'Authentication required';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount <> round(p_amount, 2) then
    raise exception 'Enter a valid withdrawal amount greater than zero with up to two decimal places';
  end if;

  select mp.role::text into v_role
  from public.member_profiles mp
  where mp.id = v_member_id and mp.account_status = 'active'
  for update;

  if not found or v_role not in ('distributor', 'manager', 'mobile_stockist', 'branch_operator') then
    raise exception 'An active Distributor or Manager account is required';
  end if;

  select coalesce(sum(cl.commission_amount), 0)
    into v_unilevel
  from public.commission_ledger cl
  where cl.earner_id = v_member_id and cl.status = 'approved';

  select coalesce(sum(pcl.commission_amount), 0)
    into v_positional
  from public.positional_commission_ledger pcl
  where pcl.earner_id = v_member_id and pcl.status = 'approved';

  select coalesce(sum(jl.bonus_amount), 0)
    into v_leadership
  from public.jp_distributor_leadership_bonus_ledger jl
  where jl.upline_member_id = v_member_id and jl.status = 'approved';

  select coalesce(sum(wr.requested_amount), 0)
    into v_claimed
  from public.withdrawal_requests wr
  where wr.member_id = v_member_id
    and wr.status in ('pending', 'approved', 'paid');

  v_available := greatest(v_unilevel + v_positional + v_leadership - v_claimed, 0);

  if v_available < 300 then
    raise exception 'A minimum combined available commission of PHP 300 is required';
  end if;
  if p_amount > v_available then
    raise exception 'Requested amount exceeds available commission (PHP %)', to_char(v_available, 'FM999999990.00');
  end if;

  insert into public.withdrawal_requests (member_id, requested_amount, status)
  values (v_member_id, p_amount, 'pending')
  returning id into v_request_id;

  return v_request_id;
end;
$$;

-- Backfill rank evaluation for the three member positions. Existing history is retained;
-- the evaluator inserts only missing qualification rows.
do $$
declare
  v_member record;
begin
  for v_member in
    select id
    from public.member_profiles
    where role::text in ('distributor', 'mobile_stockist', 'branch_operator')
  loop
    perform public.amanah_evaluate_promotional_rank(v_member.id);
  end loop;
end;
$$;

commit;
