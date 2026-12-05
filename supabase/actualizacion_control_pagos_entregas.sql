begin;
alter table public.payments add column if not exists payment_method text not null default 'unknown';
alter table public.payments add column if not exists bank text;
alter table public.payments add column if not exists payment_date date;
update public.payments set payment_date=(paid_at at time zone 'America/Guayaquil')::date where payment_date is null;
alter table public.payments alter column payment_date set default (now() at time zone 'America/Guayaquil')::date;
alter table public.payments alter column payment_date set not null;
do $$ begin if not exists(select 1 from pg_constraint where conname='yori_payment_method_check') then
 alter table public.payments add constraint yori_payment_method_check check(payment_method in ('unknown','transfer','cash') and (bank is null or bank in ('unknown','pichincha','guayaquil')) and (payment_method='transfer' or bank is null));
end if; end $$;
create or replace function public.yori_save_visual_products(p_client uuid,p_items jsonb,p_revision timestamptz)
returns public.clients language plpgsql security invoker set search_path=public as $$
declare person public.clients; item jsonb; part public.purchase_parts; amount numeric:=0; previous numeric:=0; other_discount numeric; qty integer; old_qty integer; bought integer; excluded integer; snapshot jsonb; products numeric; interest numeric;
begin
 select * into person from public.clients where id=p_client and owner_id=auth.uid() for update;
 if not found then raise exception 'No se encontró la persona.'; end if;
 if person.updated_at is distinct from p_revision then raise exception 'La persona cambió. Cierra y vuelve a abrir sus productos.'; end if;
 if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)>500 then raise exception 'Revisa la lista de productos (máximo 500 unidades).'; end if;
 if (select count(*)<>count(distinct value->>'id') from jsonb_array_elements(p_items)) then raise exception 'Hay marcas repetidas.'; end if;
 for item in select value from jsonb_array_elements(p_items) loop
  if nullif(item->>'id','') is null or nullif(trim(item->>'label'),'') is null or length(item->>'label')>160 or coalesce(item->>'state','') not in ('pending','bought','not_bought','not_arrived') then raise exception 'Completa la descripción y el estado de cada producto.'; end if;
  if not exists(select 1 from public.captures where id=(item->>'capture_id')::uuid and client_id=p_client and owner_id=auth.uid()) then raise exception 'La captura no pertenece a esta persona.'; end if;
  if (item->>'x')::numeric is null or (item->>'y')::numeric is null or (item->>'x')::numeric not between 0 and 1 or (item->>'y')::numeric not between 0 and 1 then raise exception 'Marca el producto dentro de la captura.'; end if;
  if item->>'state' in ('bought','not_arrived') then
   if not exists(select 1 from public.purchase_parts where id=(item->>'part_id')::uuid and client_id=p_client and owner_id=auth.uid()) then raise exception 'Selecciona la compra de este producto.'; end if;
  elsif nullif(item->>'part_id','') is not null then raise exception 'Un producto sin comprar no debe tener compra asignada.'; end if;
  if coalesce((item->>'deduction')::numeric,-1)<0 or (item->>'deduction')::numeric>=10000000000 or round((item->>'deduction')::numeric,2)<>(item->>'deduction')::numeric then raise exception 'Usa un descuento válido, con máximo dos decimales.'; end if;
  if item->>'state' not in ('not_bought','not_arrived') and (item->>'deduction')::numeric<>0 then raise exception 'Solo se descuentan productos no entregados.'; end if;
  amount:=amount+(item->>'deduction')::numeric;
 end loop;
 select coalesce(sum(deduction) filter(where visual_adjustment),0),coalesce(sum(deduction) filter(where not visual_adjustment),0) into previous,other_discount from public.incidents where client_id=p_client;
 if amount+other_discount>person.products_total then raise exception 'Los descuentos superan el valor de productos. Revisa los descuentos anteriores para no duplicarlos.'; end if;
 -- Validate delivery dates independently of purchase and arrival.
 for item in select value from jsonb_array_elements(p_items) loop
  if nullif(item->>'delivered_on','') is not null then
   perform (item->>'delivered_on')::date;
   if item->>'state'<>'bought' or not coalesce((item->>'received')::boolean,(select status='received' from public.purchase_parts where id=(item->>'part_id')::uuid),false) then raise exception 'Solo se pueden entregar productos comprados y recibidos.'; end if;
  end if;
 end loop;
 -- Only change the units represented by marks; preserve older purchases without marks.
 if person.product_quantity is null then raise exception 'Completa primero el total de productos de la persona.'; end if;
 if jsonb_array_length(p_items)>person.product_quantity then raise exception 'Hay más marcas que unidades pedidas. Quita las marcas repetidas o corrige el total.'; end if;
 for part in select * from public.purchase_parts where client_id=p_client order by id for update loop
  select count(*) into qty from jsonb_array_elements(p_items) i where i->>'part_id'=part.id::text;
  select count(*) into old_qty from jsonb_array_elements(coalesce(person.visual_products,'[]')) i where i->>'part_id'=part.id::text;
  if part.purchased_quantity is null then
   if qty<>old_qty then raise exception 'Completa las cantidades de la compra anterior antes de corregirla.'; end if;
   continue;
  end if;
  qty:=part.purchased_quantity-old_qty+qty;
  if (select count(*) from jsonb_array_elements(p_items) i where i->>'part_id'=part.id::text and coalesce((i->>'legacy_attach')::boolean,false) and not exists(select 1 from jsonb_array_elements(coalesce(person.visual_products,'[]')) o where o->>'id'=i->>'id'))>part.purchased_quantity-old_qty then raise exception 'No quedan suficientes unidades antiguas sin identificar en esa compra.'; end if;
  qty:=qty-(select count(*) from jsonb_array_elements(p_items) i where i->>'part_id'=part.id::text and coalesce((i->>'legacy_attach')::boolean,false) and not exists(select 1 from jsonb_array_elements(coalesce(person.visual_products,'[]')) o where o->>'id'=i->>'id'));
  if qty<0 then raise exception 'Las unidades anteriores no coinciden con las marcas. Revisa la compra.'; end if;
  update public.purchase_parts set purchased_quantity=qty,status=case when qty=0 then 'reassigned' when status='reassigned' then 'in_transit' else status end where id=part.id;
 end loop;
 select coalesce(sum(purchased_quantity),0) into bought from public.purchase_parts where client_id=p_client;
 select count(*) into excluded from jsonb_array_elements(p_items) i where i->>'state'='not_bought';
 if bought+excluded>person.product_quantity then raise exception 'Las unidades compradas y descartadas superan el total del cliente.'; end if;
 if amount>0 then
  insert into public.incidents(client_id,incident_type,description,deduction,visual_adjustment)
  values(p_client,'other','Descuento por productos no entregados',amount,true)
  on conflict(client_id) where visual_adjustment do update set deduction=excluded.deduction,description=excluded.description;
 else delete from public.incidents where client_id=p_client and visual_adjustment; end if;
 snapshot:=person.price_snapshot;
 if snapshot is not null and amount<>previous then
  products:=(snapshot->>'products')::numeric+previous-amount;
  if products<0 then raise exception 'El descuento supera el precio confirmado. Revisa primero el precio final.'; end if;
  interest:=case when snapshot->>'interest_mode'='percent' then round(products*(snapshot->>'interest_value')::numeric/100,2) else (snapshot->>'interest')::numeric end;
  snapshot:=snapshot||jsonb_build_object('products',products,'interest',interest);
 end if;
 select coalesce(jsonb_agg((i-'legacy_attach')||jsonb_build_object('x',0.07,'received',case when i->>'state'='bought' then coalesce((i->>'received')::boolean,(select status='received' from public.purchase_parts where id=(i->>'part_id')::uuid),false) else false end) order by ordinal),'[]') into p_items from jsonb_array_elements(p_items) with ordinality a(i,ordinal);
 update public.clients set visual_products=p_items,pending_products='[]',price_snapshot=snapshot,pricing_needs_review=person.pricing_needs_review,
 is_closed=case when bought+excluded<person.product_quantity then false else person.is_closed end
 where id=p_client returning * into person;
 -- Reconcile only individually identified units; never invent arrival for unmarked legacy units.
 for part in select * from public.purchase_parts where client_id=p_client order by id for update loop
  if part.purchased_quantity=0 or part.purchased_quantity is null then continue; end if;
  select count(*) into qty from jsonb_array_elements(p_items) i where i->>'part_id'=part.id::text and (i->>'state'='not_arrived' or (i->>'state'='bought' and (i->>'received')::boolean));
  select count(*) into old_qty from jsonb_array_elements(p_items) i where i->>'part_id'=part.id::text;
  if old_qty=0 then continue; end if;
  if qty=part.purchased_quantity or (part.status='received' and qty=old_qty) then
   update public.purchase_parts set status='received',arrived_at=coalesce(arrived_at,clock_timestamp()) where id=part.id;
  else
   update public.purchase_parts set status='in_transit',arrived_at=null where id=part.id;
  end if;
 end loop;
 update public.purchases p set status=case
  when exists(select 1 from public.purchase_parts pp where pp.purchase_id=p.id and pp.status in ('pending','in_transit')) then
   case when exists(select 1 from public.purchase_parts pp where pp.purchase_id=p.id and pp.status='received') or exists(select 1 from public.clients c,jsonb_array_elements(c.visual_products) i join public.purchase_parts pp on pp.id=(i->>'part_id')::uuid where pp.purchase_id=p.id and i->>'state'='bought' and coalesce((i->>'received')::boolean,false)) then 'partially_received' else 'in_transit' end
  else 'received' end
 where p.id in(select purchase_id from public.purchase_parts where client_id=p_client);
 if exists(select 1 from public.purchase_parts where client_id=p_client and status in ('pending','in_transit')) then update public.clients set is_closed=false where id=p_client returning * into person; end if;
 return person;
end; $$;



create or replace function public.yori_confirm_price_v2(p_client uuid,p_pounds numeric,p_mode text,p_interest numeric,p_show_minimum boolean,p_show_maximum boolean,p_revision timestamptz)
returns public.clients language plpgsql security invoker set search_path=public as $$
declare person public.clients; maximum numeric;
begin
 select * into person from public.yori_confirm_price(p_client,p_pounds,p_mode,p_interest,p_show_minimum,p_revision);
 maximum:=(person.freight_policy->>'maximum')::numeric;
 if p_show_maximum and p_pounds>maximum then raise exception 'El cobro acordado supera el máximo. Corrige el cobro o desactiva la aclaración del máximo.'; end if;
 update public.clients set price_snapshot=price_snapshot||jsonb_build_object('show_maximum',coalesce(p_show_maximum,false),'maximum_charge',maximum) where id=p_client returning * into person;
 return person;
end; $$;
revoke all on function public.yori_confirm_price_v2(uuid,numeric,text,numeric,boolean,boolean,timestamptz) from public;
grant execute on function public.yori_confirm_price_v2(uuid,numeric,text,numeric,boolean,boolean,timestamptz) to authenticated;
commit;
