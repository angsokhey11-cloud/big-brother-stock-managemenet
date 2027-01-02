-- Independent Stock Adjustment permissions; no inventory or user grants changed.
insert into public.app_module_catalog(module_key,module_group,module_name,description,sort_order,allow_create,allow_edit,allow_approve,admin_only,active,permission_level,parent_module_key,route_key,route_action,menu_path,manager_visible,backend_module_keys)
values('route.stock-adjustment','Stock','Stock Adjustment','View Stock Swap and create balanced same-group SKU corrections; expiry and count remain admin-only.',411,true,false,false,false,true,'SUBMENU','Stock Management','stock-adjustment','view','Stock › Stock Adjustment',true,'{}'::text[]);
create or replace function bb_inventory_v2.can_adjust(p_action text) returns boolean language sql stable set search_path to '' as $fn$
select public.bb_is_active_user() and p_action in ('view','create') and (public.bb_is_admin() or (public.bb_has_module_access('route.stock-adjustment','view') and (p_action='view' or public.bb_has_module_access('route.stock-adjustment','create'))))
$fn$;
revoke all on function bb_inventory_v2.can_adjust(text) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.bb_stock_save_adjustment(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_request_id text := nullif(trim(coalesce(p_payload->>'requestId','')),'');
  v_existing public.stock_movement_requests%rowtype;
  v_activity_date date := coalesce(nullif(p_payload->>'activityDate','')::date,current_date);
  v_location_code text := nullif(trim(coalesce(p_payload->>'locationCode','')),'');
  v_location_name text;
  v_controller_id text := nullif(trim(coalesce(p_payload->>'inventoryControllerStaffId','')),'');
  v_controller_name text;
  v_reference_no text := nullif(trim(coalesce(p_payload->>'referenceNo','')),'');
  v_reason_code text := upper(trim(coalesce(p_payload->>'reasonCode','')));
  v_reason_name text := nullif(trim(coalesce(p_payload->>'reasonName','')),'');
  v_note text := nullif(trim(coalesce(p_payload->>'note','')),'');
  v_items jsonb := coalesce(p_payload->'items','[]'::jsonb);
  v_item jsonb;
  v_product public.products%rowtype;
  v_direction text;
  v_qty numeric;
  v_purchased numeric;
  v_zero numeric;
  v_before numeric;
  v_after numeric;
  v_avg numeric;
  v_transfer_cost numeric := null;
  v_total_out_value numeric := 0;
  v_booked_out_value numeric := 0;
  v_booked_in_value numeric := 0;
  v_line_cost numeric;
  v_line_value numeric;
  v_remaining_in numeric := 0;
  v_out_costs jsonb := '{}'::jsonb;
  v_total_out numeric := 0;
  v_total_in numeric := 0;
  v_movement_id text;
  v_transaction_id text;
  v_revision text;
  v_lines jsonb := '[]'::jsonb;
  v_deltas jsonb := '[]'::jsonb;
  v_response jsonb;
  v_seen text[] := array[]::text[];
  v_value_impact numeric;
begin
  if not public.bb_is_active_user() or not bb_inventory_v2.can_adjust('create') then
    raise exception 'Stock Adjustment Create access denied';
  end if;

  if not public.bb_stock_ready_internal() then
    raise exception 'Stock Supabase cutover is not ready yet';
  end if;

  perform pg_advisory_xact_lock(hashtext('BB_STOCK_WRITE'));
  if p_payload->>'adjustmentType'='COUNT' then
    return bb_inventory_v2.adjust_count(p_payload);
  end if;
  if p_payload->>'adjustmentType'='EXPIRY' then
    return bb_inventory_v2.adjust_expiry(p_payload);
  end if;

  if (select enabled from bb_inventory_v2.control where singleton) and v_request_id is null then raise exception 'Unified adjustment requires request ID';end if;
  if v_request_id is null then
    v_request_id := 'STKSWAPREQ-'||
      to_char(clock_timestamp() at time zone 'Asia/Phnom_Penh','YYYYMMDDHH24MISSMS')||
      '-'||substr(md5(random()::text),1,6);
  end if;

  select * into v_existing
  from public.stock_movement_requests
  where request_id=v_request_id;

  if found then
    if (select enabled from bb_inventory_v2.control where singleton) and
      (v_existing.created_by is distinct from auth.uid() or v_existing.response_payload->>'requestFingerprint' is distinct from md5(p_payload::text))
    then raise exception 'Stock swap request ID reused with different data or actor';end if;
    return v_existing.response_payload||
      jsonb_build_object('duplicate',true,'requestId',v_request_id);
  end if;

  if v_location_code is null then
    raise exception 'Warehouse Location is required';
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
  from public.locations l
  where l.location_code=v_location_code;

  if v_controller_id is null then
    raise exception 'Inventory Controller is required';
  end if;

  select s.staff_name into v_controller_name
  from public.staff s
  where s.staff_id=v_controller_id
    and lower(coalesce(s.status,'active'))='active';

  if not found then
    raise exception 'Inventory Controller was not found or is inactive';
  end if;

  if v_reason_code not in ('SKU_SWAP','PHYSICAL_COUNT','DATA_CORRECTION','OTHER') then
    raise exception 'Swap Adjustment Reason is required';
  end if;

  if v_reason_name is null then
    v_reason_name := case v_reason_code
      when 'SKU_SWAP' then 'SKU / Product Correction'
      when 'PHYSICAL_COUNT' then 'Physical Count Reclassification'
      when 'DATA_CORRECTION' then 'Data Entry Correction'
      else 'Other'
    end;
  end if;

  if v_reason_code='OTHER' and v_note is null then
    raise exception 'Note is required when Adjustment Reason is Other';
  end if;

  if jsonb_typeof(v_items)<>'array' or jsonb_array_length(v_items)<2 then
    raise exception 'Stock Swap requires at least one OUT product and one IN product';
  end if;

  if (select enabled from bb_inventory_v2.control where singleton) then
    return bb_inventory_v2.save_legacy_swap(p_payload,v_request_id,v_activity_date,v_location_code,coalesce(v_location_name,v_location_code),
     v_controller_id,v_controller_name,v_reason_code,v_reason_name,v_reference_no,v_note);
  end if;
  perform bb_inventory_v2.validate_swap_basis(v_items,false);
  -- Validate the complete swap before writing anything.
  for v_item in select value from jsonb_array_elements(v_items)
  loop
    if nullif(trim(coalesce(v_item->>'productCode','')),'') is null then
      raise exception 'Product Code is required';
    end if;

    if trim(v_item->>'productCode')=any(v_seen) then
      raise exception 'Product % was added more than once',v_item->>'productCode';
    end if;
    v_seen:=array_append(v_seen,trim(v_item->>'productCode'));

    select * into v_product
    from public.products
    where product_code=trim(v_item->>'productCode')
      and coalesce(active,true)=true
      and coalesce(track_stock,true)=true
      and upper(coalesce(item_type,'PRODUCT'))='PRODUCT';

    if not found then
      raise exception 'Product % was not found, inactive, or is not stock tracked',v_item->>'productCode';
    end if;

    v_direction:=upper(trim(coalesce(v_item->>'direction','')));
    if v_direction='INCREASE' then v_direction:='IN'; end if;
    if v_direction='DECREASE' then v_direction:='OUT'; end if;
    if v_direction not in ('IN','OUT') then
      raise exception '%: Swap Type must be IN or OUT',v_product.product_name;
    end if;

    v_qty:=coalesce(nullif(v_item->>'qty','')::numeric,0);
    if v_qty<=0 then
      raise exception '%: Swap Qty must be greater than 0',v_product.product_name;
    end if;

    select
      coalesce(sum(
        case
          when upper(coalesce(a.to_bucket,''))='WAREHOUSE_GOOD'
           and coalesce(a.to_location_code,a.location_code)=v_location_code
          then a.qty else 0
        end
        -
        case
          when upper(coalesce(a.from_bucket,''))='WAREHOUSE_GOOD'
           and coalesce(a.from_location_code,a.location_code)=v_location_code
          then a.qty else 0
        end
      ),0),
      coalesce(sum(
        case
          when upper(coalesce(a.to_bucket,''))='WAREHOUSE_ZERO_COST'
           and coalesce(a.to_location_code,a.location_code)=v_location_code
          then a.qty else 0
        end
        -
        case
          when upper(coalesce(a.from_bucket,''))='WAREHOUSE_ZERO_COST'
           and coalesce(a.from_location_code,a.location_code)=v_location_code
          then a.qty else 0
        end
      ),0)
    into v_purchased,v_zero
    from public.stock_activity a
    where a.product_code=v_product.product_code;

    if v_direction='OUT' then
      if v_qty>v_purchased+0.000001 then
        raise exception '%: Swap OUT Qty % exceeds Purchased Warehouse Qty %. Zero-Cost stock cannot be used by Stock Adjustment.',
          v_product.product_name,v_qty,v_purchased;
      end if;

      v_avg:=round(public.bb_stock_average_cost_internal(v_product.product_code),4);
      if v_avg<=0 then
        raise exception '%: Purchased stock has no valid cost. Fix its cost history before using Stock Swap.',v_product.product_name;
      end if;

      -- Preserve the true OUT cost of every SKU; many-to-many is valid when total quantity balances.
      v_out_costs:=v_out_costs||jsonb_build_object(v_product.product_code,v_avg);
      v_total_out_value:=v_total_out_value+(v_qty*v_avg);
      v_booked_out_value:=v_booked_out_value+round(v_qty*v_avg,2);

      v_total_out:=v_total_out+v_qty;
    else
      v_total_in:=v_total_in+v_qty;
    end if;
  end loop;

  if v_total_out<=0 or v_total_in<=0 then
    raise exception 'Stock Swap must contain both OUT and IN quantities';
  end if;

  if abs(v_total_out-v_total_in)>0.0001 then
    raise exception 'Stock Swap is not balanced. Total OUT % must equal Total IN %.',
      v_total_out,v_total_in;
  end if;

  v_transfer_cost:=round(v_total_out_value/v_total_in,4);
  if v_transfer_cost<=0 then
    raise exception 'Stock Swap could not determine a valid Purchased inventory cost';
  end if;
  v_remaining_in:=v_total_in;

  v_movement_id:=public.bb_next_prefixed_id(
    'public.stock_activity'::regclass,'movement_id','STK',6
  );

  for v_item in select value from jsonb_array_elements(v_items)
  loop
    select * into v_product
    from public.products
    where product_code=trim(v_item->>'productCode');

    v_direction:=upper(trim(coalesce(v_item->>'direction','')));
    if v_direction='INCREASE' then v_direction:='IN'; end if;
    if v_direction='DECREASE' then v_direction:='OUT'; end if;
    v_qty:=(v_item->>'qty')::numeric;

    select
      coalesce(sum(
        case
          when upper(coalesce(a.to_bucket,''))='WAREHOUSE_GOOD'
           and coalesce(a.to_location_code,a.location_code)=v_location_code
          then a.qty else 0
        end
        -
        case
          when upper(coalesce(a.from_bucket,''))='WAREHOUSE_GOOD'
           and coalesce(a.from_location_code,a.location_code)=v_location_code
          then a.qty else 0
        end
      ),0)
    into v_purchased
    from public.stock_activity a
    where a.product_code=v_product.product_code;

    v_before:=v_purchased;
    v_after:=case when v_direction='IN' then v_before+v_qty else v_before-v_qty end;
    if v_direction='OUT' then
      -- Each outgoing SKU retains its own validated weighted-average cost.
      v_line_cost:=(v_out_costs->>v_product.product_code)::numeric;
      v_line_value:=-round(v_qty*v_line_cost,2);
    else
      -- All incoming SKUs share the weighted transfer cost; assign any cent
      -- rounding remainder to the final IN line to balance posted ledger values.
      v_line_cost:=v_transfer_cost;
      v_remaining_in:=v_remaining_in-v_qty;
      if abs(v_remaining_in)<=0.0001 then
        v_line_value:=v_booked_out_value-v_booked_in_value;
      else
        v_line_value:=round(v_qty*v_total_out_value/v_total_in,2);
      end if;
      if v_line_value<0 then
        raise exception 'Stock Swap incoming value is invalid after rounding';
      end if;
      v_booked_in_value:=v_booked_in_value+v_line_value;
    end if;
    v_value_impact:=v_line_value;

    v_transaction_id:=public.bb_next_prefixed_id(
      'public.stock_activity'::regclass,'transaction_id','TRX',6
    );

    if v_direction='OUT' then
      insert into public.stock_activity(
        transaction_id,activity_date,activity_type,
        product_code,product_name_snapshot,qty,unit_snapshot,
        location_code,from_location_code,
        inventory_controller_staff_id,inventory_controller_name_snapshot,
        reference_no,note,source_created_at,movement_id,
        flow,movement_type,from_bucket,to_bucket,
        source_entity_type,source_id,source_name,
        unit_cost,line_value,location_name_snapshot,client_request_id
      ) values(
        v_transaction_id,v_activity_date,'Stock Swap Out',
        v_product.product_code,v_product.product_name,v_qty,coalesce(v_product.unit,''),
        v_location_code,v_location_code,
        v_controller_id,v_controller_name,
        v_reference_no,v_note,now(),v_movement_id,
        'OUTFLOW','STOCK_ADJUSTMENT','WAREHOUSE_GOOD','ADJUSTMENT_SWAP',
        'ADJUSTMENT_SWAP',v_reason_code,v_reason_name,
        v_line_cost,v_line_value,
        coalesce(v_location_name,v_location_code),v_request_id
      );
    else
      insert into public.stock_activity(
        transaction_id,activity_date,activity_type,
        product_code,product_name_snapshot,qty,unit_snapshot,
        location_code,to_location_code,
        inventory_controller_staff_id,inventory_controller_name_snapshot,
        reference_no,note,source_created_at,movement_id,
        flow,movement_type,from_bucket,to_bucket,
        source_entity_type,source_id,source_name,
        unit_cost,line_value,location_name_snapshot,client_request_id
      ) values(
        v_transaction_id,v_activity_date,'Stock Swap In',
        v_product.product_code,v_product.product_name,v_qty,coalesce(v_product.unit,''),
        v_location_code,v_location_code,
        v_controller_id,v_controller_name,
        v_reference_no,v_note,now(),v_movement_id,
        'INFLOW','STOCK_ADJUSTMENT','ADJUSTMENT_SWAP','WAREHOUSE_GOOD',
        'ADJUSTMENT_SWAP',v_reason_code,v_reason_name,
        v_line_cost,v_line_value,
        coalesce(v_location_name,v_location_code),v_request_id
      );
    end if;

    v_lines:=v_lines||jsonb_build_array(jsonb_build_object(
      'productCode',v_product.product_code,
      'productName',v_product.product_name,
      'unit',coalesce(v_product.unit,''),
      'direction',v_direction,
      'qty',v_qty,
      'beforeQty',v_before,
      'afterQty',v_after,
      'transferCost',v_line_cost,
      'valueImpact',v_value_impact
    ));

    v_deltas:=v_deltas||jsonb_build_array(jsonb_build_object(
      'productCode',v_product.product_code,
      'productName',v_product.product_name,
      'warehouseDelta',case when v_direction='IN' then v_qty else -v_qty end,
      'warehousePurchasedDelta',case when v_direction='IN' then v_qty else -v_qty end,
      'warehouseZeroCostDelta',0,
      'batchPendingDelta',0,
      'totalGoodDelta',case when v_direction='IN' then v_qty else -v_qty end,
      'damagedDelta',0
    ));
  end loop;

  if abs(v_booked_out_value-v_booked_in_value)>0.000001 then
    raise exception 'Stock Swap ledger value is not balanced';
  end if;
  v_revision:=public.bb_stock_touch_revision_internal();

  v_response:=jsonb_build_object(
    'success',true,
    'version','STOCK-SWAP-ADJUSTMENT-V3',
    'revision',v_revision,
    'requestId',v_request_id,
    'movementId',v_movement_id,
    'movementType','STOCK_ADJUSTMENT',
    'activityDate',v_activity_date::text,
    'locationCode',v_location_code,
    'locationName',coalesce(v_location_name,v_location_code),
    'controllerId',v_controller_id,
    'controllerName',v_controller_name,
    'reasonCode',v_reason_code,
    'reasonName',v_reason_name,
    'totalOutQty',v_total_out,
    'totalInQty',v_total_in,
    'transferCost',v_transfer_cost,
    'totalOutValue',v_booked_out_value,
    'totalInValue',v_booked_in_value,
    'inventoryValueChange',v_booked_in_value-v_booked_out_value,
    'lines',v_lines,
    'deltas',v_deltas,
    'message','Many-to-many Stock Swap saved. Quantity and posted inventory value balance; individual OUT SKU costs preserved. Zero-Cost stock untouched.'
  );

  insert into public.stock_movement_requests(
    request_id,movement_id,response_payload,created_by
  ) values(
    v_request_id,v_movement_id,v_response,auth.uid()
  );

  return v_response;
end;
$function$;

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
  with recent as (
    select
      a.movement_id,
      min(a.activity_date) as activity_date,
      max(a.created_at) as created_at,
      max(a.inventory_controller_name_snapshot) as controller_name,
      max(a.location_name_snapshot) as location_name,
      max(a.reference_no) as reference_no,
      max(a.source_name) as reason,
      count(distinct a.product_code) as product_count,
      sum(case when upper(coalesce(a.flow,''))='INFLOW' then a.qty else -a.qty end) as net_qty
    from public.stock_activity a
    where upper(coalesce(a.movement_type,''))='STOCK_ADJUSTMENT'
     and (not (select enabled from bb_inventory_v2.control where singleton) or public.bb_has_location_access(a.location_code))
    group by a.movement_id
    order by max(a.created_at) desc
    limit 12
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'movementId',r.movement_id,
    'activityDate',r.activity_date::text,
    'createdAt',to_char(r.created_at at time zone 'Asia/Phnom_Penh','YYYY-MM-DD HH24:MI:SS'),
    'controllerName',coalesce(r.controller_name,''),
    'locationName',coalesce(r.location_name,''),
    'referenceNo',coalesce(r.reference_no,''),
    'reason',coalesce(r.reason,''),
    'productCount',r.product_count,
    'netQty',r.net_qty
  ) order by r.created_at desc),'[]'::jsonb)
  into v_recent
  from recent r;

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
$function$;

CREATE OR REPLACE FUNCTION bb_inventory_v2.adjust_expiry(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare actor uuid:=auth.uid(); rid text:=nullif(btrim(p->>'requestId'),''); code text:=nullif(btrim(p->>'productCode'),'');
 scope text:=p->>'scope'; loc text; day date:=(now() at time zone 'Asia/Phnom_Penh')::date;
 old_date date; new_date date; q numeric; why text:=nullif(btrim(p->>'reason'),'');
 old_req public.stock_movement_requests%rowtype; b public.stock_batches%rowtype;
 before_pool bb_inventory_v2.pool%rowtype; after_pool bb_inventory_v2.pool%rowtype;e bb_inventory_v2.event%rowtype;
 old_qty numeric;new_qty numeric; response jsonb;rev text;aid bigint; staff_id text;
begin
 if actor is null or public.bb_is_active_user() is not true or public.bb_is_admin() is not true or bb_inventory_v2.can_adjust('create') is not true then raise exception 'Admin expiry adjustment access required';end if;
 if (select enabled from bb_inventory_v2.control where singleton) is not true then raise exception 'Expiry adjustment requires Inventory V2';end if;
 if rid is null or code is null or why is null or length(why)>500 or coalesce(scope,'') !~ '^[WB]:.+$' then raise exception 'Product, scope, unique request and correction reason are required';end if;
 if left(scope,2)='W:' then
  loc:=substr(scope,3);
  -- Legacy technical warehouse compatibility is company-wide; only the
  -- reconciled default warehouse is supported until multi-warehouse migration.
  if loc is distinct from public.bb_stock_default_warehouse_internal() then raise exception 'Warehouse expiry adjustment requires reconciled default warehouse';end if;
 elsif left(scope,2)='B:' then
  select * into b from public.stock_batches where batch_id=substr(scope,3) for update;
  if not found or upper(coalesce(b.status,''))<>'OPEN' then raise exception 'Open batch required';end if;
  loc:=b.location_code;
 end if;
 if public.bb_has_location_access(loc) is not true or not exists(select 1 from public.locations where location_code=loc and active) then raise exception 'Expiry adjustment location access denied';end if;
 staff_id:=public.bb_actor_staff_id();
 if nullif(staff_id,'') is null then raise exception 'Signed-in inventory controller required';end if;
 select * into old_req from public.stock_movement_requests where request_id=rid;
 if found then
  if old_req.created_by is distinct from actor or old_req.response_payload->>'expiryFingerprint' is distinct from md5(p::text) then raise exception 'Expiry adjustment request reused';end if;
  return old_req.response_payload||jsonb_build_object('duplicate',true);
 end if;
 if not exists(select 1 from public.products where product_code=code and coalesce(track_stock,true) and upper(coalesce(item_type,'PRODUCT'))='PRODUCT') then raise exception 'Tracked product required';end if;
 if coalesce(p->>'qty','') !~ '^[0-9]+([.][0-9]+)?$' then raise exception 'Invalid expiry quantity';end if;
 q:=(p->>'qty')::numeric;
 if q<=0 or q<>round(q,4) then raise exception 'Invalid expiry quantity';end if;
 if coalesce(p->>'fromExpiry','')='' or coalesce(p->>'toExpiry','')='' or p->>'toExpiry'='unknown' then raise exception 'Actual printed destination expiry is required';end if;
 old_date:=nullif(p->>'fromExpiry','unknown')::date;new_date:=(p->>'toExpiry')::date;
 if not isfinite(new_date) or new_date::text<>p->>'toExpiry' or (old_date is not null and (not isfinite(old_date) or old_date::text<>p->>'fromExpiry')) or old_date is not distinct from new_date then raise exception 'Choose two distinct valid expiry dates';end if;
 perform pg_advisory_xact_lock(hashtextextended('bb-inv2-sku:'||code,0));
 select * into strict before_pool from bb_inventory_v2.pool where product_code=code and pool_key='GOOD' for update;
 -- Re-use the canonical scope reader, which verifies technical counters.
 perform bb_inventory_v2.scope_plan(scope);
 old_qty:=coalesce((select qty from bb_inventory_v2.lot where product_code=code and pool_key='GOOD' and scope_key=scope and expiry_key=coalesce(old_date,'infinity'::date)),0);
 new_qty:=coalesce((select qty from bb_inventory_v2.lot where product_code=code and pool_key='GOOD' and scope_key=scope and expiry_key=new_date),0);
 if old_qty<q then raise exception 'Available expiry quantity changed; refresh stock';end if;
 e:=bb_inventory_v2.post('expiry-correction:'||rid,'EXPIRY_ADJUST',code,day,actor::text,rid,q,scope,scope,old_date,new_date);
 select * into strict after_pool from bb_inventory_v2.pool where product_code=code and pool_key='GOOD';
 if to_jsonb(before_pool)<>to_jsonb(after_pool) or e.cogs_usd<>0 or e.expense_usd<>0 then raise exception 'Expiry correction changed inventory value or cost';end if;
 insert into public.bb_audit_log(actor_user_id,actor_staff_id,module,action,record_type,record_id,reference_no,reason,before_state,after_state,metadata)
 values(actor,staff_id,'Stock Management','EXPIRY_CORRECTION','inventory_expiry',code,rid,why,
 jsonb_build_object('scope',scope,'fromExpiry',coalesce(old_date::text,'unknown'),'fromQty',old_qty,'toExpiry',new_date,'toQty',new_qty,'poolQty',before_pool.qty,'poolValue',before_pool.value_usd),
 jsonb_build_object('scope',scope,'fromExpiry',coalesce(old_date::text,'unknown'),'fromQty',old_qty-q,'toExpiry',new_date,'toQty',new_qty+q,'poolQty',after_pool.qty,'poolValue',after_pool.value_usd),
 jsonb_build_object('inventoryCostVersion',2,'eventId',e.event_id)) returning audit_id into aid;
 rev:=public.bb_stock_touch_revision_internal();
 response:=jsonb_build_object('success',true,'requestId',rid,'eventId',e.event_id,'auditId',aid,'revision',rev,'expiryFingerprint',md5(p::text),'fromQty',old_qty-q,'toQty',new_qty+q,'inventoryCostVersion',2);
 insert into public.stock_movement_requests(request_id,movement_id,response_payload,created_by) values(rid,e.event_id,response,actor);
 return response;
end $function$;

CREATE OR REPLACE FUNCTION bb_inventory_v2.adjust_count(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare actor uuid:=auth.uid(); rid text:=nullif(btrim(p->>'requestId'),''); code text:=nullif(btrim(p->>'productCode'),'');
 loc text:=public.bb_stock_default_warehouse_internal(); scope text:=p->>'scope'; day date:=(now() at time zone 'Asia/Phnom_Penh')::date;
 day_exp date; expected numeric; counted numeric; before_qty numeric; delta numeric; q numeric;
 why text:=nullif(btrim(p->>'reason'),''); evidence text:=nullif(btrim(p->>'costEvidence'),'');
 explicit_cost numeric; val numeric; bp_qty numeric;bp_value numeric; after_qty numeric;after_value numeric;
 old_req public.stock_movement_requests%rowtype; prod public.products%rowtype; e bb_inventory_v2.event%rowtype;
 loc_name text; staff text; staff_name text; compat jsonb; movement text; k text; trx text; bucket text;
 rem numeric; paid numeric; free numeric; piece numeric; booked numeric; piece_value numeric; n integer:=0;
 response jsonb; aid bigint; rev text;
begin
 if actor is null or public.bb_is_active_user() is not true or public.bb_is_admin() is not true or bb_inventory_v2.can_adjust('create') is not true then raise exception 'Admin count adjustment access required';end if;
 if (select enabled from bb_inventory_v2.control where singleton) is not true then raise exception 'Count adjustment requires Inventory V2';end if;
 if scope is distinct from 'W:'||loc or public.bb_has_location_access(loc) is not true then raise exception 'Count adjustment requires authorized default warehouse';end if;
 select location_name into strict loc_name from public.locations where location_code=loc and active;
 staff:=public.bb_actor_staff_id();select s.staff_name into strict staff_name from public.staff s where s.staff_id=staff;
 if rid is null or length(rid)>160 or code is null or why is null or length(why)>500 or coalesce(p->>'expiryDate','')='' then raise exception 'Product, expiry, request and count reason required';end if;
 if coalesce(p->>'expectedQty','') !~ '^[0-9]+([.][0-9]+)?$' or coalesce(p->>'countedQty','') !~ '^[0-9]+([.][0-9]+)?$' then raise exception 'Valid recorded and counted quantities required';end if;
 expected:=(p->>'expectedQty')::numeric; counted:=(p->>'countedQty')::numeric;
 if expected<>round(expected,4) or counted<>round(counted,4) or greatest(expected,counted)>=1e10 then raise exception 'Invalid count precision or quantity';end if;
 day_exp:=nullif(p->>'expiryDate','unknown')::date;
 if day_exp is not null and (not isfinite(day_exp) or day_exp::text<>p->>'expiryDate') then raise exception 'Invalid recorded expiry';end if;
 perform pg_advisory_xact_lock(hashtext('BB_STOCK_WRITE'));
 perform pg_advisory_xact_lock(hashtextextended('bb-inv2-sku:'||code,0));
 select * into old_req from public.stock_movement_requests where request_id=rid;
 if found then
  if old_req.created_by is distinct from actor or old_req.response_payload->>'countFingerprint' is distinct from md5(p::text) then raise exception 'Count adjustment request reused';end if;
  return old_req.response_payload||jsonb_build_object('duplicate',true);
 end if;
 select * into strict prod from public.products where product_code=code and coalesce(active,true) and coalesce(track_stock,true) and upper(coalesce(item_type,'PRODUCT'))='PRODUCT';
 compat:=bb_inventory_v2.scope_plan(scope)->code;
 paid:=coalesce((compat->>'purchased')::numeric,0);free:=coalesce((compat->>'zero')::numeric,0);
 select coalesce(sum(qty),0) into before_qty from bb_inventory_v2.lot where product_code=code and pool_key='GOOD' and scope_key=scope and expiry_key=coalesce(day_exp,'infinity'::date);
 if before_qty<>expected then raise exception 'Recorded quantity changed; refresh stock';end if;
 delta:=counted-before_qty;q:=abs(delta);
 if delta=0 then raise exception 'No count difference';end if;
 select qty,value_usd into bp_qty,bp_value from bb_inventory_v2.pool where product_code=code and pool_key='GOOD' for update;
 bp_qty:=coalesce(bp_qty,0);bp_value:=coalesce(bp_value,0);
 if delta>0 then
  if day_exp is null then raise exception 'Actual expiry required for excess stock';end if;
  if bp_qty>0 then
   if p?'approvedUnitCost' or p?'costEvidence' then raise exception 'Existing moving average must be used';end if;
   val:=round(bp_value*q/bp_qty,6);
  else
   if coalesce(p->>'approvedUnitCost','') !~ '^[0-9]+([.][0-9]+)?$' or evidence is null or length(evidence)>500 then raise exception 'Approved USD unit cost and evidence required without an existing cost pool';end if;
   explicit_cost:=(p->>'approvedUnitCost')::numeric;
   if explicit_cost<>round(explicit_cost,6) or explicit_cost>=1e8 then raise exception 'Invalid approved unit cost';end if;
   val:=round(explicit_cost*q,6);
  end if;
 elsif p?'approvedUnitCost' or p?'costEvidence' then raise exception 'Missing stock must use current carrying value';end if;
 movement:=public.bb_next_prefixed_id('public.stock_activity'::regclass,'movement_id','STK',6);
 k:=jsonb_build_array('count',movement,code)::text;
 insert into bb_inventory_v2.bridge_group values(k,movement,'INVENTORY_COUNT',code,day,loc,actor,q);
 if delta>0 then
  e:=bb_inventory_v2.link_post(k,1,'COUNT_GAIN',code,day,actor,q,null,scope,null,day_exp,val);
 else
  e:=bb_inventory_v2.link_post(k,1,'COUNT_LOSS',code,day,actor,q,scope,null,day_exp,null);
 end if;
 rem:=q;booked:=round(e.value_usd,2);
 while rem>0 loop
  n:=n+1;
  if delta>0 then piece:=rem;bucket:='WAREHOUSE_GOOD';
  elsif free>0 then piece:=least(free,rem);free:=free-piece;bucket:='WAREHOUSE_ZERO_COST';
  else piece:=rem;paid:=paid-piece;bucket:='WAREHOUSE_GOOD';if paid<0 then raise exception 'Insufficient technical compatibility quantity';end if;end if;
  piece_value:=case when piece=rem then booked else round(booked*piece/rem,2) end;
  booked:=booked-piece_value;rem:=rem-piece;
  trx:=public.bb_next_prefixed_id('public.stock_activity'::regclass,'transaction_id','TRX',6);
  insert into public.stock_activity(transaction_id,activity_date,activity_type,product_code,product_name_snapshot,qty,unit_snapshot,
   location_code,from_location_code,to_location_code,location_name_snapshot,inventory_controller_staff_id,inventory_controller_name_snapshot,reference_no,note,source_created_at,
   movement_id,flow,movement_type,from_bucket,to_bucket,source_entity_type,source_id,source_name,unit_cost,line_value,expiry_date,client_request_id)
  values(trx,day,case when delta>0 then 'Inventory Count Gain' else 'Inventory Count Loss' end,code,prod.product_name,piece,coalesce(prod.unit,''),
   loc,case when delta<0 then loc end,case when delta>0 then loc end,loc_name,staff,staff_name,rid,why,now(),movement,
   case when delta>0 then 'INFLOW' else 'OUTFLOW' end,'INVENTORY_COUNT',case when delta>0 then 'ADJUSTMENT_COUNT' else bucket end,
   case when delta>0 then bucket else 'ADJUSTMENT_COUNT' end,'INVENTORY_COUNT',rid,'Inventory Count Adjustment',round(e.value_usd/q,4),
   case when delta>0 then piece_value else -piece_value end,day_exp,rid);
  insert into bb_inventory_v2.bridge_row values(trx,k,case when delta>0 then 'ADJUSTMENT_COUNT' else bucket end,case when delta>0 then bucket else 'ADJUSTMENT_COUNT' end,piece);
 end loop;
 insert into public.bb_flow_expiry(request_id,line_no,movement_id,product_code,src,dst,expiry_date,qty,actor,document_no)
 values(rid,1,movement,code,case when delta<0 then scope end,case when delta>0 then scope end,day_exp,q,actor,rid);
 perform bb_inventory_v2.scope_plan(scope);
 select qty,value_usd into strict after_qty,after_value from bb_inventory_v2.pool where product_code=code and pool_key='GOOD';
 if after_qty<>bp_qty+delta or after_value<>bp_value+(case when delta>0 then e.value_usd else -e.value_usd end) or e.cogs_usd<>0 or e.expense_usd<>0 then raise exception 'Count adjustment accounting conservation failed';end if;
 insert into public.bb_audit_log(actor_user_id,actor_staff_id,module,action,record_type,record_id,reference_no,reason,before_state,after_state,metadata)
 values(actor,staff,'Stock Management','INVENTORY_COUNT_ADJUSTMENT','inventory_count',code,rid,why,
 jsonb_build_object('scope',scope,'expiry',coalesce(day_exp::text,'unknown'),'qty',before_qty,'poolQty',bp_qty,'poolValue',bp_value),
 jsonb_build_object('scope',scope,'expiry',coalesce(day_exp::text,'unknown'),'qty',counted,'poolQty',after_qty,'poolValue',after_value),
 jsonb_build_object('eventId',e.event_id,'movementId',movement,'approvedUnitCost',explicit_cost,'costEvidence',evidence,'valueDeltaUSD',after_value-bp_value)) returning audit_id into aid;
 rev:=public.bb_stock_touch_revision_internal();
 response:=jsonb_build_object('success',true,'inventoryCostVersion',2,'requestId',rid,'movementId',movement,'eventId',e.event_id,'auditId',aid,
 'countFingerprint',md5(p::text),'revision',rev,'recordedQty',before_qty,'countedQty',counted,'quantityDelta',delta,'valueDeltaUSD',after_value-bp_value);
 insert into public.stock_movement_requests(request_id,movement_id,response_payload,created_by) values(rid,movement,response,actor);
 return response;
end $function$;

CREATE OR REPLACE FUNCTION bb_inventory_v2.save_legacy_swap(p_payload jsonb, p_request text, p_day date, p_location text, p_location_name text, p_controller text, p_controller_name text, p_reason text, p_reason_name text, p_reference text, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
 actor uuid:=auth.uid();scope_v2 text:='W:'||p_location;items jsonb:=p_payload->'items';item jsonb;part jsonb;
 outs jsonb:='[]';ins jsonb:='[]';seen text[]:='{}';code text;direction text;q numeric;part_qty numeric;expiry text;
 p public.products%rowtype;movement text;key text;ev record;row_id text;
 current_paid numeric;current_zero numeric;available numeric;old_qty jsonb:='{}';counts jsonb:='{}';
 total numeric;total_qty numeric;booked numeric;out_value numeric:=0;in_value numeric:=0;out_exact numeric:=0;in_exact numeric:=0;
 row_value numeric;piece_value numeric;piece_qty numeric;remaining numeric;split_bucket text;split_id integer;
 line_total numeric;line_qty numeric;delta_p numeric;delta_z numeric;delta numeric;
 lines jsonb:='[]';deltas jsonb:='[]';response jsonb;rev text;before_qty numeric;
begin
 if actor is null or public.bb_is_active_user() is not true or bb_inventory_v2.can_adjust('create') is not true
 or public.bb_has_location_access(p_location) is not true or p_controller is distinct from public.bb_actor_staff_id() or not (select enabled from bb_inventory_v2.control where singleton)
 then raise exception 'Stock swap access denied';end if;
 if nullif(p_request,'') is null or jsonb_typeof(items) is distinct from 'array' or jsonb_array_length(items)<2 then raise exception 'Invalid stock swap';end if;
 -- The enclosing writer acquired BB_STOCK_WRITE already. Keep it here too
 -- for direct privileged integrations and acquire SKU locks before reading.
 perform pg_advisory_xact_lock(hashtext('BB_STOCK_WRITE'));
 for item in select value from jsonb_array_elements(items) loop
  code:=nullif(btrim(item->>'productCode'),'');
  if code is null or code=any(seen) then raise exception 'Unique stock SKU required';end if;
  seen:=array_append(seen,code);
  select * into p from public.products where product_code=code and coalesce(active,true) and coalesce(track_stock,true) and upper(coalesce(item_type,'PRODUCT'))='PRODUCT';
  if not found then raise exception 'Invalid tracked stock product %',code;end if;
  direction:=upper(btrim(item->>'direction'));
  if direction='INCREASE' then direction:='IN';elsif direction='DECREASE' then direction:='OUT';end if;
  q:=(item->>'qty')::numeric;
  if direction is null or direction not in ('IN','OUT') or q is null or q<=0 or q<>round(q,4)
   or jsonb_typeof(item->'expiryParts') is distinct from 'array' or jsonb_array_length(item->'expiryParts')=0
   then raise exception 'Swap requires quantity and expiry plan';end if;
  part_qty:=0;
  for part in select value from jsonb_array_elements(item->'expiryParts') loop
   expiry:=nullif(part->>'expiryDate','');piece_qty:=(part->>'qty')::numeric;
   if expiry is null or (direction='IN' and expiry='unknown') or piece_qty is null or piece_qty<=0 or piece_qty<>round(piece_qty,4) then raise exception 'Verified swap expiry/quantity required';end if;
   part_qty:=part_qty+piece_qty;
   if direction='OUT' then outs:=outs||jsonb_build_array(jsonb_build_object('productCode',code,'qty',piece_qty,'expiryDate',expiry));
   else ins:=ins||jsonb_build_array(jsonb_build_object('productCode',code,'qty',piece_qty,'expiryDate',expiry));end if;
  end loop;
  if q<>part_qty then raise exception 'Swap expiry quantity mismatch';end if;
 end loop;
 for code in select unnest(seen) order by 1 loop
  perform pg_advisory_xact_lock(hashtextextended('bb-inv2-sku:'||code,0));
  -- Legacy technical paid/free counts must agree with physical V2 stock.
  select coalesce(sum(case when a.to_bucket='WAREHOUSE_GOOD' and coalesce(a.to_location_code,a.location_code)=p_location then a.qty else 0 end -
    case when a.from_bucket='WAREHOUSE_GOOD' and coalesce(a.from_location_code,a.location_code)=p_location then a.qty else 0 end),0),
   coalesce(sum(case when a.to_bucket='WAREHOUSE_ZERO_COST' and coalesce(a.to_location_code,a.location_code)=p_location then a.qty else 0 end -
    case when a.from_bucket='WAREHOUSE_ZERO_COST' and coalesce(a.from_location_code,a.location_code)=p_location then a.qty else 0 end),0)
  into current_paid,current_zero from public.stock_activity a where a.product_code=code;
  select coalesce(sum(l.qty),0) into available from bb_inventory_v2.lot l where l.product_code=code and l.pool_key='GOOD' and l.scope_key=scope_v2;
  if current_paid<0 or current_zero<0 or current_paid+current_zero<>available then raise exception 'Legacy/V2 stock mismatch for %',code;end if;
  old_qty:=jsonb_set(old_qty,array[code],to_jsonb(available),true);
  counts:=jsonb_set(counts,array[code],jsonb_build_object('p',current_paid,'z',current_zero),true);
 end loop;
 movement:=public.bb_next_prefixed_id('public.stock_activity'::regclass,'movement_id','STK',6);
 total:=bb_inventory_v2.post_swap(movement,p_day,actor::text,scope_v2,outs,ins);
 booked:=round(total,2);
 select sum((x->>'qty')::numeric) into total_qty from jsonb_array_elements(outs) x;
 -- Link V2 events to real stock_activity documents. Allocate cent
 -- snapshots cumulatively by direction so legacy total also balances.
 for item in select value from jsonb_array_elements(items) loop
  code:=btrim(item->>'productCode');direction:=upper(btrim(item->>'direction'));
  if direction='INCREASE' then direction:='IN';elsif direction='DECREASE' then direction:='OUT';end if;
  q:=(item->>'qty')::numeric;before_qty:=(old_qty->>code)::numeric;
  select * into p from public.products where product_code=code;
  key:=jsonb_build_array('swap',movement,code)::text;
  insert into bb_inventory_v2.bridge_group values(key,movement,'STOCK_ADJUSTMENT',code,p_day,p_location,actor,q);
  current_paid:=(counts->code->>'p')::numeric;current_zero:=(counts->code->>'z')::numeric;
  line_total:=0;line_qty:=0;delta_p:=0;delta_z:=0;
  -- Request IDs contain ordered part numbers, but exact sum does not rely
  -- on the order. This order is stable for deterministic cent rounding.
  for ev in select * from bb_inventory_v2.event e where e.request_ref=movement and e.product_code=code and e.kind=case when direction='OUT' then 'SWAP_OUT' else 'SWAP_IN' end order by e.event_id loop
   insert into bb_inventory_v2.bridge_event values(ev.event_id,key);
   if direction='OUT' then
    out_exact:=out_exact+ev.value_usd;row_value:=round(out_exact,2)-out_value;out_value:=out_value+row_value;
    remaining:=ev.qty;split_id:=0;
    -- Consume zero technical units first; never select a valuation source.
    while remaining>0 loop
     split_id:=split_id+1;
     if current_zero>0 then
      piece_qty:=least(current_zero,remaining);current_zero:=current_zero-piece_qty;delta_z:=delta_z-piece_qty;split_bucket:='WAREHOUSE_ZERO_COST';
     else
      piece_qty:=remaining;current_paid:=current_paid-piece_qty;delta_p:=delta_p-piece_qty;split_bucket:='WAREHOUSE_GOOD';
      if current_paid<0 then raise exception 'Insufficient legacy compatibility stock';end if;
     end if;
     piece_value:=case when piece_qty=remaining then row_value else round(row_value*piece_qty/remaining,2) end;
     remaining:=remaining-piece_qty;row_value:=row_value-piece_value;
     row_id:=public.bb_next_prefixed_id('public.stock_activity'::regclass,'transaction_id','TRX',6);
     insert into public.stock_activity(transaction_id,activity_date,activity_type,product_code,product_name_snapshot,qty,unit_snapshot,
      location_code,from_location_code,location_name_snapshot,inventory_controller_staff_id,inventory_controller_name_snapshot,reference_no,note,source_created_at,movement_id,flow,movement_type,
      from_bucket,to_bucket,source_entity_type,source_id,source_name,unit_cost,line_value,expiry_date,client_request_id)
     values(row_id,p_day,'Stock Swap Out',code,p.product_name,piece_qty,coalesce(p.unit,''),p_location,p_location,p_location_name,p_controller,p_controller_name,p_reference,p_note,now(),movement,'OUTFLOW','STOCK_ADJUSTMENT',
      split_bucket,'ADJUSTMENT_SWAP','ADJUSTMENT_SWAP',p_reason,p_reason_name,round(ev.value_usd/ev.qty,4),-piece_value,ev.source_expiry,p_request);
     insert into bb_inventory_v2.bridge_row values(row_id,key,split_bucket,'ADJUSTMENT_SWAP',piece_qty);
     line_total:=line_total-piece_value;line_qty:=line_qty+piece_qty;
    end loop;
   else
    in_exact:=in_exact+ev.value_usd;row_value:=round(in_exact,2)-in_value;in_value:=in_value+row_value;
    row_id:=public.bb_next_prefixed_id('public.stock_activity'::regclass,'transaction_id','TRX',6);
    insert into public.stock_activity(transaction_id,activity_date,activity_type,product_code,product_name_snapshot,qty,unit_snapshot,
      location_code,to_location_code,location_name_snapshot,inventory_controller_staff_id,inventory_controller_name_snapshot,reference_no,note,source_created_at,movement_id,flow,movement_type,
      from_bucket,to_bucket,source_entity_type,source_id,source_name,unit_cost,line_value,expiry_date,client_request_id)
    values(row_id,p_day,'Stock Swap In',code,p.product_name,ev.qty,coalesce(p.unit,''),p_location,p_location,p_location_name,p_controller,p_controller_name,p_reference,p_note,now(),movement,'INFLOW','STOCK_ADJUSTMENT',
      'ADJUSTMENT_SWAP','WAREHOUSE_GOOD','ADJUSTMENT_SWAP',p_reason,p_reason_name,round(ev.value_usd/ev.qty,4),row_value,ev.target_expiry,p_request);
    insert into bb_inventory_v2.bridge_row values(row_id,key,'ADJUSTMENT_SWAP','WAREHOUSE_GOOD',ev.qty);
    delta_p:=delta_p+ev.qty;line_total:=line_total+row_value;line_qty:=line_qty+ev.qty;
   end if;
  end loop;
  if line_qty<>q then raise exception 'Swap bridge quantity mismatch';end if;
  delta:=delta_p+delta_z;
  if delta<>(case when direction='OUT' then -q else q end) then raise exception 'Swap compatibility delta mismatch';end if;
  lines:=lines||jsonb_build_array(jsonb_build_object('productCode',code,'productName',p.product_name,'unit',p.unit,'direction',direction,'qty',q,'beforeQty',before_qty,'afterQty',before_qty+delta,'transferCost',round(abs(line_total)/q,4),'valueImpact',line_total));
  deltas:=deltas||jsonb_build_array(jsonb_build_object('productCode',code,'productName',p.product_name,'warehouseDelta',delta,'warehousePurchasedDelta',delta_p,'warehouseZeroCostDelta',delta_z,'batchPendingDelta',0,'totalGoodDelta',delta,'damagedDelta',0));
 end loop;
 if out_exact<>total or in_exact<>total or out_value<>booked or in_value<>booked then raise exception 'Swap compatibility value mismatch';end if;
 rev:=public.bb_stock_touch_revision_internal();
 response:=jsonb_build_object('success',true,'version','STOCK-SWAP-ADJUSTMENT-V2-UNIFIED','inventoryCostVersion',2,'revision',rev,
  'requestId',p_request,'movementId',movement,'movementType','STOCK_ADJUSTMENT','activityDate',p_day::text,'locationCode',p_location,'locationName',p_location_name,
  'controllerId',p_controller,'controllerName',p_controller_name,'reasonCode',p_reason,'reasonName',p_reason_name,
  'totalOutQty',total_qty,'totalInQty',total_qty,'transferCost',round(total/total_qty,6),'totalOutValue',booked,'totalInValue',booked,
  'inventoryValueChange',0,'carryingValueUsd',total,'lines',lines,'deltas',deltas,
  'requestFingerprint',md5(p_payload::text),'message','Stock swap saved. Unified inventory carrying value and total quantity conserved.');
 insert into public.stock_movement_requests(request_id,movement_id,response_payload,created_by) values(p_request,movement,response,actor);
 return response;
end $function$;
CREATE OR REPLACE FUNCTION public.bb_stock_movement_by_request_id(p_request_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r public.stock_movement_requests%rowtype;
begin
  if not public.bb_is_active_user() or not (public.bb_stock_keyin_route_access('view') or bb_inventory_v2.can_adjust('view')) then raise exception 'Stock Management access denied'; end if;
  select * into r from public.stock_movement_requests where request_id=trim(coalesce(p_request_id,''));
  if not found then return jsonb_build_object('success',true,'found',false,'requestId',trim(coalesce(p_request_id,'')),'revision',(select revision::text from public.stock_cutover_state where state_id='MAIN')); end if;
  if r.response_payload->>'movementType'='STOCK_ADJUSTMENT' or r.response_payload ? 'expiryFingerprint' or r.response_payload ? 'countFingerprint' then
    if not bb_inventory_v2.can_adjust('view') or (r.created_by is distinct from auth.uid() and not public.bb_is_admin()) then raise exception 'Stock Adjustment request access denied';end if;
    if (r.response_payload ? 'expiryFingerprint' or r.response_payload ? 'countFingerprint') and not public.bb_is_admin() then raise exception 'Admin adjustment access required';end if;
    if nullif(r.response_payload->>'locationCode','') is not null and not public.bb_has_location_access(r.response_payload->>'locationCode') then raise exception 'Stock Adjustment location access denied';end if;
  elsif not public.bb_stock_keyin_route_access('view') then raise exception 'Stock Management access denied';
  end if;
  return r.response_payload || jsonb_build_object('success',true,'found',true,'duplicate',true,'requestId',r.request_id,'movementId',r.movement_id,'revision',(select revision::text from public.stock_cutover_state where state_id='MAIN'));
end;
$function$;