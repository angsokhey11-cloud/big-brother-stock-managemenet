CREATE OR REPLACE FUNCTION public.bb_stock_adjustment_snapshot(p_location_code text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_location_code text := coalesce(nullif(trim(coalesce(p_location_code,'')),''), public.bb_stock_default_warehouse_internal());
  v_location_name text;
  v_products jsonb;
  v_locations jsonb;
  v_staff jsonb;
  v_recent jsonb;
begin
  if not public.bb_is_active_user() or not bb_inventory_v2.can_adjust('view') then
    raise exception 'Stock Adjustment View access denied';
  end if;

  if not exists(
    select 1 from public.locations l
    where l.location_code=v_location_code and coalesce(l.active,true)=true
  ) then
    raise exception 'Warehouse Location % is not active',v_location_code;
  end if;

  if not public.bb_has_location_access(v_location_code) then
    raise exception 'You do not have access to Warehouse Location %',v_location_code;
  end if;

  select l.location_name into v_location_name
  from public.locations l where l.location_code=v_location_code;

  select coalesce(jsonb_agg(jsonb_build_object(
    'locationCode',l.location_code,
    'locationName',l.location_name
  ) order by l.location_code),'[]'::jsonb)
  into v_locations
  from public.locations l
  where coalesce(l.active,true)=true and public.bb_has_location_access(l.location_code);

  select coalesce(jsonb_agg(jsonb_build_object(
    'staffId',s.staff_id,
    'staffName',s.staff_name,
    'staffCode',coalesce(s.staff_code,''),
    'position',coalesce(s.position,'')
  ) order by s.staff_name,s.staff_id),'[]'::jsonb)
  into v_staff
  from public.staff s
  where lower(coalesce(s.status,'active'))='active' and (not (select enabled from bb_inventory_v2.control where singleton) or s.staff_id=public.bb_actor_staff_id());

  if (select enabled from bb_inventory_v2.control where singleton) then
   if auth.uid() is null then raise exception 'Stock Management access denied';end if;
   v_products:=bb_inventory_v2.adjustment_products(v_location_code);
  else
  with product_balances as (
    select
      p.product_code,
      p.product_name,
      coalesce(p.category,'') as category,
      coalesce(p.unit,'') as unit,
      coalesce(p.barcode,'') as barcode,
      coalesce(sum(
        case when upper(coalesce(a.to_bucket,''))='WAREHOUSE_GOOD' and coalesce(a.to_location_code,a.location_code)=v_location_code then a.qty else 0 end
        -
        case when upper(coalesce(a.from_bucket,''))='WAREHOUSE_GOOD' and coalesce(a.from_location_code,a.location_code)=v_location_code then a.qty else 0 end
      ),0)::numeric as purchased_qty,
      coalesce(sum(
        case when upper(coalesce(a.to_bucket,''))='WAREHOUSE_ZERO_COST' and coalesce(a.to_location_code,a.location_code)=v_location_code then a.qty else 0 end
        -
        case when upper(coalesce(a.from_bucket,''))='WAREHOUSE_ZERO_COST' and coalesce(a.from_location_code,a.location_code)=v_location_code then a.qty else 0 end
      ),0)::numeric as zero_cost_qty,
      public.bb_stock_average_cost_internal(p.product_code) as average_cost
    from public.products p
    left join public.stock_activity a on a.product_code=p.product_code
    where coalesce(p.active,true)=true
      and coalesce(p.track_stock,true)=true
      and upper(coalesce(p.item_type,'PRODUCT'))='PRODUCT'
    group by p.product_code,p.product_name,p.category,p.unit,p.barcode
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'productCode',b.product_code,
    'productName',b.product_name,
    'category',b.category,
    'unit',b.unit,
    'barcode',b.barcode,
    'warehousePurchased',b.purchased_qty,
    'warehouseZeroCost',b.zero_cost_qty,
    'warehousePhysical',b.purchased_qty+b.zero_cost_qty,
    'averageCost',b.average_cost,
    'stockValue',round(b.purchased_qty*b.average_cost,2)
  ) order by b.product_name,b.product_code),'[]'::jsonb)
  into v_products
  from product_balances b;
  end if;

  -- Both engines expose the exact same server-calculated swap eligibility.
  select coalesce(jsonb_agg(x.value||jsonb_build_object('swapGroupCode',b.j->>'groupCode','swapCost',b.j->'cost','swapCostSource',b.j->>'source') order by x.ord),'[]'::jsonb)
  into v_products
  from jsonb_array_elements(v_products) with ordinality x(value,ord)
  cross join lateral (select bb_inventory_v2.swap_basis(x.value->>'productCode',(select enabled from bb_inventory_v2.control where singleton)) j) b;
  -- Read-only history for the selected, already-authorized warehouse.
  with recent as (
    select a.movement_id, max(a.created_at) as created_at
    from public.stock_activity a
    where upper(coalesce(a.movement_type,''))='STOCK_ADJUSTMENT'
      and a.location_code=v_location_code
      and nullif(trim(a.movement_id),'') is not null
      and not exists (
        select 1 from public.stock_activity other
        where other.movement_id=a.movement_id
          and (other.location_code is distinct from v_location_code
               or upper(coalesce(other.movement_type,''))<>'STOCK_ADJUSTMENT')
      )
    group by a.movement_id
    order by max(a.created_at) desc, a.movement_id desc
    limit 12
  ), detail as (
    select r.movement_id, r.created_at,
      min(a.activity_date) as activity_date,
      max(a.inventory_controller_name_snapshot) as controller_name,
      max(a.location_name_snapshot) as location_name,
      max(a.reference_no) as reference_no,
      max(a.source_name) as reason,
      count(distinct a.product_code) as product_count,
      sum(case when upper(coalesce(a.flow,''))='INFLOW' then a.qty else -a.qty end) as net_qty,
      coalesce(sum(a.qty) filter (where upper(a.flow)='OUTFLOW'),0) as out_qty,
      coalesce(sum(a.qty) filter (where upper(a.flow)='INFLOW'),0) as in_qty,
      case when count(a.line_value) filter (where upper(a.flow)='OUTFLOW')=count(*) filter (where upper(a.flow)='OUTFLOW')
           then sum(abs(a.line_value)) filter (where upper(a.flow)='OUTFLOW') end as out_value,
      case when count(a.line_value) filter (where upper(a.flow)='INFLOW')=count(*) filter (where upper(a.flow)='INFLOW')
           then sum(abs(a.line_value)) filter (where upper(a.flow)='INFLOW') end as in_value,
      jsonb_agg(distinct a.note) filter(where nullif(trim(a.note),'') is not null) as notes,
      jsonb_agg(jsonb_build_object(
        'productCode',a.product_code,
        'productName',coalesce(nullif(a.product_name_snapshot,''),a.product_code),
        'unit',a.unit_snapshot,'flow',upper(a.flow),
        'qty',a.qty,'unitCost',a.unit_cost,'lineValue',a.line_value,
        'expiryDate',a.expiry_date
      ) order by case when upper(a.flow)='OUTFLOW' then 0 else 1 end,
        a.product_name_snapshot,a.product_code,a.expiry_date,a.transaction_id) as lines
    from recent r
    join public.stock_activity a on a.movement_id=r.movement_id
      and a.location_code=v_location_code
      and upper(coalesce(a.movement_type,''))='STOCK_ADJUSTMENT'
    group by r.movement_id,r.created_at
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'movementId',r.movement_id,
    'activityDate',r.activity_date::text,
    'createdAt',to_char(r.created_at at time zone 'Asia/Phnom_Penh','YYYY-MM-DD HH24:MI:SS'),
    'controllerName',coalesce(r.controller_name,''),
    'locationCode',v_location_code,
    'locationName',coalesce(r.location_name,v_location_name,v_location_code),
    'referenceNo',coalesce(r.reference_no,''),
    'reason',coalesce(r.reason,''),
    'productCount',r.product_count,
    'netQty',r.net_qty,
    'outQty',r.out_qty,'inQty',r.in_qty,'outValue',r.out_value,'inValue',r.in_value,
    'notes',coalesce(r.notes,'[]'::jsonb),'lines',r.lines
  ) order by r.created_at desc,r.movement_id desc),'[]'::jsonb)
  into v_recent
  from detail r;

  return jsonb_build_object(
    'success',true,'inventoryCostVersion',case when (select enabled from bb_inventory_v2.control where singleton) then 2 else 1 end,
    'canCreateAdjustment',bb_inventory_v2.can_adjust('create'),
    'canAdjustExpiry',(select enabled from bb_inventory_v2.control where singleton) and public.bb_is_admin() and bb_inventory_v2.can_adjust('create'),
    'locationCode',v_location_code,
    'locationName',coalesce(v_location_name,v_location_code),
    'locations',v_locations,
    'staff',v_staff,
    'products',v_products,
    'recent',v_recent,
    'generatedAt',to_char(now() at time zone 'Asia/Phnom_Penh','YYYY-MM-DD HH24:MI:SS')
  );
end;
$function$
