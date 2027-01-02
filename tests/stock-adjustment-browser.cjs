// Run with Playwright installed in the CI temp directory. Test-only fixture, no production requests.
const fs=require('node:fs'),http=require('node:http'),path=require('node:path'),assert=require('node:assert/strict');
const {chromium}=require('playwright');
const root=process.env.STOCK_ROOT||path.resolve(__dirname,'..');
const recent=[{movementId:'STK-TEST',activityDate:'2027-01-02',createdAt:'2027-01-02 17:10:00',reason:'SKU Correction',locationCode:'PP-01',controllerName:'Test Controller',productCount:2,netQty:0,outQty:16,inQty:16,outValue:7.2,inValue:7.2,notes:['Test memo'],lines:[{flow:'OUTFLOW',productName:'Sample Milk',productCode:'P1',qty:16,unit:'btl',unitCost:.45,lineValue:-7.2,expiryDate:null},{flow:'INFLOW',productName:'Sample Mixed Milk',productCode:'P2',qty:16,unit:'btl',unitCost:.45,lineValue:7.2,expiryDate:'2027-01-28'}]}];
const product=(code,name,available)=>({productCode:code,productName:name,warehouseQty:available,swapCost:.45,swapCostSource:'CURRENT_CARRYING_COST',swapGroupCode:'MILK',unit:'btl',expiryLots:[{expiryDate:'2027-01-28',qty:available}]});
const snap={inventoryCostVersion:2,canCreateAdjustment:true,canAdjustExpiry:true,generatedAt:'2027-01-02 17:10:00',locationCode:'PP-01',locationName:'Phnom Penh',locations:[{locationCode:'PP-01',locationName:'Phnom Penh'}],staff:[{staffId:'SID-001',staffName:'Inventory Controller'}],products:[product('P1','Sample Milk',50),product('P2','Sample Mixed Milk',10)],recent};
const adapter='window.BBStockAdapter={rpc:async(fn)=>{if(fn!=="bb_stock_adjustment_snapshot")throw Error("Unexpected RPC: "+fn);return '+JSON.stringify(snap)+'}};';
const server=http.createServer((req,res)=>{const file=new URL(req.url,'http://127.0.0.1').pathname.slice(1);if(file==='supabase-stock-adapter.js'){res.setHeader('Content-Type','text/javascript');res.end(adapter);return}if(['adjustment.html','adjustment-mobile.html'].includes(file)){res.setHeader('Content-Type','text/html; charset=utf-8');res.end(fs.readFileSync(path.join(root,file)));return}res.writeHead(404);res.end()});
(async()=>{
 await new Promise(ok=>server.listen(0,'127.0.0.1',ok));const base='http://127.0.0.1:'+server.address().port+'/';
 const browser=await chromium.launch({executablePath:process.env.CHROME_PATH||undefined,headless:true,args:['--no-sandbox']});
 try{
 for(const [file,w,h] of [['adjustment.html',1366,900],['adjustment.html',1024,768],['adjustment-mobile.html',390,844],['adjustment-mobile.html',320,740]]){
  const page=await browser.newPage({viewport:{width:w,height:h}});const errors=[];page.on('pageerror',e=>errors.push(String(e)));
  await page.goto(base+file);await page.locator('.swap-history-item').first().waitFor();
  assert.match(await page.locator('.swap-history-summary').first().innerText(),/OUT 16.*IN 16.*\$7.20 transferred/s);
  await page.locator('.swap-history-item summary').first().click();
  assert.equal(await page.locator('.swap-history-item[open] .swap-history-line').count(),2);
  assert.match(await page.locator('.swap-history-item[open]').innerText(),/Quantity balanced · Value balanced/);
  await page.locator('#recentSearch').fill('Sample Mixed Milk');assert.equal(await page.locator('.swap-history-item').count(),1);
  await page.locator('#recentSearch').fill('no-match');assert.equal(await page.locator('.swap-history-item').count(),0);
  await page.locator('#recentSearch').fill('');
  await page.evaluate(()=>scrollTo(0,0));
  const geometry=await page.evaluate(()=>({scrollWidth:document.documentElement.scrollWidth,title:document.querySelector('.title').getBoundingClientRect().toJSON(),actions:document.querySelector('.top-actions').getBoundingClientRect().toJSON()}));
  assert.ok(geometry.scrollWidth<=w+1,JSON.stringify(geometry));
  assert.equal(await page.locator('.adjustment-icon').count(),1);
  if(file.includes('mobile')){assert.ok(geometry.title.width>w*.8);assert.ok(geometry.actions.y>=geometry.title.bottom);assert.ok(await page.locator('#saveBtn').isVisible());}
  await page.locator('#productSearch').fill('Sample Milk');await page.locator('.result').first().click();
  assert.match(await page.locator('#selectedName').innerText(),/Sample Milk/);
  assert.deepEqual(errors,[]);
  if(process.env.UI_SCREENSHOTS){fs.mkdirSync(process.env.UI_SCREENSHOTS,{recursive:true});await page.evaluate(()=>scrollTo(0,0));await page.screenshot({path:path.join(process.env.UI_SCREENSHOTS,w+'.png')});}
  await page.close();console.log('PASS responsive Stock Adjustment '+file+' '+w+'px');
 }
 }finally{await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1}).finally(()=>server.close());