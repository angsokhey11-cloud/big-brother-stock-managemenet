-- Inventory V2: same-group SKU swaps consolidate carrying cost; legacy equal-cost rule unchanged.
-- No table/data changes; private role grants and existing posting logic remain intact.
do $guard$
begin
 if md5((select prosrc from pg_proc where oid='bb_inventory_v2.validate_swap_basis(jsonb,boolean)'::regprocedure)) <> 'd70c4054151e6a9b5cec3fa08d830850' then
   raise exception 'Swap validation changed since review; abort migration';
 end if;
end $guard$;
CREATE OR REPLACE FUNCTION bb_inventory_v2.validate_swap_basis(p_items jsonb, p_v2 boolean)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare i jsonb; b jsonb; g text; code text; first_group text; rate numeric; first_rate numeric; direction text; q numeric; out_qty numeric:=0; in_qty numeric:=0; outs text[]:='{}'; ins text[]:='{}'; 
begin
 if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items)<2 then raise exception 'Invalid Stock Swap plan';end if;
 -- Hold mapping stable until posting completes.
 lock table public.product_groups,public.product_group_mapping in share mode;
 for i in select value from jsonb_array_elements(p_items) loop
  code:=nullif(btrim(i->>'productCode'),'');direction:=upper(btrim(i->>'direction'));q:=(i->>'qty')::numeric;
  if direction='INCREASE' then direction:='IN';elsif direction='DECREASE' then direction:='OUT';end if;
  if code is null or direction is null or direction not in ('IN','OUT') or q is null or q<=0 or q<>round(q,case when p_v2 then 6 else 4 end) then raise exception 'Invalid swap SKU, direction or quantity';end if;
  b:=bb_inventory_v2.swap_basis(code,p_v2);g:=b->>'groupCode';rate:=(b->>'cost')::numeric;
  if g is null then raise exception 'Stock Swap requires an active product group: %',code;end if;
  if rate is null or rate<=0 then raise exception 'Stock Swap requires a known positive cost: %',code;end if;
  if direction='OUT' and b->>'source'<>'CURRENT_CARRYING_COST' then raise exception 'Stock Swap OUT requires known carrying cost: %',code;end if;
  if first_group is null then first_group:=g;first_rate:=rate;end if;
  if g<>first_group then raise exception 'Stock Swap requires the same product group: %',code;end if;
  -- V2 transfers actual OUT carrying value into IN, so unequal known averages are valid.
  -- Keep the historical legacy exact-cost guard when V2 is disabled.
  if p_v2 is not true and rate<>first_rate then raise exception 'Stock Swap costs must match: % has %, expected %',code,rate,first_rate;end if;
  if direction='OUT' then outs:=array_append(outs,code);out_qty:=out_qty+q;
  else ins:=array_append(ins,code);in_qty:=in_qty+q;end if;
 end loop;
 if outs&&ins then raise exception 'Same SKU cannot be both OUT and IN';end if;
 if out_qty<=0 or in_qty<=0 or out_qty<>in_qty then raise exception 'Stock Swap OUT and IN quantities must match exactly';end if;
end $function$;
