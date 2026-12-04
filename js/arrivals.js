// Purchase counts and arrival counts are independent. Older parts retain their recorded arrival.
export function arrivalSummary(client,parts=[]) {
 const items=client.visual_products||[], rows=parts.filter(p=>p.client_id===client.id);
 let received=0,awaiting=0,unmapped=0,unknown=false;
 for(const part of rows){
  const marks=items.filter(i=>i.part_id===part.id&&['bought','not_arrived'].includes(i.state));
  if(part.purchased_quantity==null){if(!['pending','reassigned'].includes(part.status))unknown=true;continue;}
  const legacy=Math.max(0,part.purchased_quantity-marks.length);
  if(part.status==='received')received+=legacy;
  else if(!['lost','cancelled','reassigned'].includes(part.status)){awaiting+=legacy;unmapped+=legacy;}
  for(const mark of marks){if(mark.state==='not_arrived')continue;if(mark.received===true||(mark.received==null&&part.status==='received'))received++;else awaiting++;}
 }
 return {received,awaiting,unmapped,unknown};
}
export function effectiveReceived(item,parts){
 return item.state==='bought'&&(item.received===true||(item.received==null&&parts.find(p=>p.id===item.part_id)?.status==='received'));
}
