// Browser smoke tests use fixture data only; no live Supabase writes or payment collection.
const assert=require('node:assert/strict');
const {chromium}=require('playwright');
const http=require('node:http'), fs=require('node:fs');
const html=fs.readFileSync('index.html','utf8');
const server=http.createServer((req,res)=>{res.setHeader('Content-Type','text/html; charset=utf-8');res.end(html);});
(async()=>{await new Promise(r=>server.listen(0,'127.0.0.1',r));let browser;
try{
 browser=await chromium.launch({headless:true});
 const uid='11111111-1111-4111-8111-111111111111',tid='22222222-2222-4222-8222-222222222222';
 const today=new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Kolkata',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
 const t={id:tid,title:'Fixture Solo event',description:'Test only',format:'solo_br',status:'scheduled',entry_fee:49,prize_pool:0,max_entries:48,team_size:1,session_number:1,event_date:today,entry_enabled:false,payment_enabled:false,starts_at:today+'T17:00:00+05:30',registration_opens_at:today+'T00:00:00+05:30',registration_closes_at:today+'T16:30:00+05:30'};
 const url='http://127.0.0.1:'+server.address().port+'/';
 for(const viewport of [{width:1440,height:900},{width:390,height:844}]){
 const page=await browser.newPage({viewport,reducedMotion:'reduce'}),errors=[];
 page.on('pageerror',e=>errors.push(e.message));
 await page.route('**/*',async route=>{const u=route.request().url();if(u.startsWith(url))return route.continue();if(u.includes('@supabase/supabase-js')||u.includes('supabase.js'))return route.fulfill({contentType:'application/javascript',body:
 'window.supabase={createClient:()=>{const tables='+JSON.stringify({tournaments:[t],profiles:[{id:uid,full_name:'Fixture Player',email:'fixture@example.test',phone:'',free_fire_ign:'Fixture',free_fire_uid:'12345',account_status:'active'}]})+';const authUser='+JSON.stringify({id:uid,email:'fixture@example.test'})+';const query=(name)=>{let rows=[...(tables[name]||[])],single=false;const q={select(){return q},eq(k,v){rows=rows.filter(x=>x[k]===v);return q},in(k,v){rows=rows.filter(x=>v.includes(x[k]));return q},neq(k,v){rows=rows.filter(x=>x[k]!==v);return q},gte(){return q},gt(){return q},lt(){return q},order(){return q},limit(n){rows=rows.slice(0,n);return q},single(){single=true;return q},maybeSingle(){single=true;return q},then(resolve){return Promise.resolve({data:single?(rows[0]||null):rows,error:null}).then(resolve)}};return q;};return {from:query,rpc:(name)=>Promise.resolve({data:name==="nve_public_capacity"?[{tournament_id:tables.tournaments[0].id,remaining_slots:48}]:name==="nve_my_entry"?null:[],error:null}),auth:{getSession:()=>Promise.resolve({data:{session:{user:authUser}},error:null}),onAuthStateChange(){},getUser:()=>Promise.resolve({data:{user:authUser},error:null})}};}};'});return route.abort();});
 await page.goto(url+'#/tournaments');await page.locator('.mode-tile').first().waitFor();assert.equal(await page.locator('.mode-tile').count(),4);
 await page.locator('.mode-tile.mode-solo_br').click();await page.locator('#cal-days button').first().waitFor();await page.locator('.q-match-head').first().waitFor();assert.equal(await page.locator('.q-match-head').count(),1);
 await page.locator('[data-cal-view="week"]').click();await page.locator('#cal-days button').first().waitFor();assert.equal(await page.locator('#cal-days button').count(),7);
 await page.locator('.mode-nav a[href="#/tournaments/duo_br"]').click();await page.locator('.mode-empty').waitFor();assert.equal(await page.locator('.q-match-head').count(),0);
 await page.goto(url+'#/entries');await page.locator('.entry-overview').waitFor();assert.equal(await page.locator('.entry-overview strong').first().textContent(),'0');await page.locator('.entry-discover').waitFor();
 await page.goto(url+'#/entry/'+tid);await page.locator('.flow-summary').waitFor();assert.equal(await page.locator('#entry-reserve').count(),0);assert.equal(await page.locator('#entry-pay').count(),0);
 assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+2),'horizontal overflow');
 assert.deepEqual(errors,[]);await page.close();console.log('PASS',viewport);
 }
}finally{await browser?.close();server.close();}})().catch(e=>{console.error(e);process.exitCode=1;});
