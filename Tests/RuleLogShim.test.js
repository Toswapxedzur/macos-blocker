const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const path=require('node:path');
const script=fs.readFileSync(process.env.RULE_LOG_SHIM_PATH || path.join(__dirname,'../Sources/MacBlockerWebUI/WebAssets/chrome-shim.js'),'utf8');
const storage=new Map([['__cb_chrome_storage__',JSON.stringify({blockedGroups:[{id:'a'},{id:'b'}],ruleLog:[{group:'Old mixed log',message:'stale'}]})]]);
let logTail=Promise.resolve();
const locks={request:(_name,work)=>{const pending=logTail.then(work);logTail=pending.catch(()=>{});return pending;}};
const create=(programID="macapp")=>{
  const context=vm.createContext({console,URL,Date,Set,Math,Promise,TextEncoder,setTimeout,clearTimeout,
    navigator:{language:'en',locks},localStorage:{getItem:key=>storage.get(key)||null,setItem:(key,value)=>storage.set(key,value)},
    location:{href:'http://localhost/popup.html',origin:'http://localhost'},addEventListener(){}});
  context.window=context;context.__CB_DESKTOP_PROGRAM_ID=programID;vm.runInContext(script,context);return context;
};
(async()=>{
  let context=create();
  assert.equal(typeof context.__cbSaveRuleLog,'function','Mac uses its native export');
  assert.equal(typeof create('windowsapp').__cbSaveRuleLog,'undefined','Windows retains its WebView Blob download instead of an unsupported Mac message');
  const get=groupId=>context.chrome.runtime.sendMessage({type:'get-log-feed',groupId});
  assert.equal((await get('a')).entries.length,0,'mixed legacy buffer is discarded');
  const log=(groupId,message)=>({source:'v.log',groupId,group:'Same name',message});
  await context.__cbApplyNativeRuleLog([log('b','B kept')]);
  await context.__cbApplyNativeRuleLog(Array.from({length:240},(_,i)=>log('a',`A ${i}`)));
  await context.__cbApplyNativeRuleLog([{groupId:'a',message:'engine error'},{source:'v.log',message:'no ID'}]);
  assert.equal((await get('a')).entries.length,200);
  assert.equal((await get('b')).entries[0].message,'B kept');
  await context.__cbApplyNativeRuleLog([{source:'page-error',level:'error',groupId:'b',eventType:'panel',message:'handler failed'},
    {source:'v.log',level:'error',groupId:'a',message:'save refused'}]);
  const error=(await get('b')).entries[1];
  assert.equal(error.source,'page-error');assert.equal(error.level,'error');
  assert.equal(error.eventType,'panel');assert.equal(error.message,'handler failed');
  assert.equal((await get('a')).entries.at(-1).level,'error');
  const id=(await get('b')).entries[0].id;
  await context.__cbApplyNativeStore({blockedGroups:[{id:'a'},{id:'b'}]});
  context=create();
  assert.equal((await get('b')).entries[0].id,id,'snapshot and reload preserve independent log store and stable IDs');
  assert.equal((await get('b')).entries[1].id,error.id,'explicit errors survive snapshot and recreation');
  assert.equal((await get('b')).entries[1].level,'error');
  await context.chrome.runtime.sendMessage({type:'clear-log-feed',groupId:'a'});
  assert.equal((await get('a')).entries.length,0);
  assert.equal((await get('b')).entries.length,2);
  assert.equal((await get()).entries.length,0);
  await context.__cbApplyNativeStore({blockedGroups:[{id:'a'}]});
  assert.equal((await get('b')).entries.length,0,'deleted group drops its log');
  const oversized={version:1,groups:{a:[],b:[]}};
  for(let i=0;i<30;i++){
    const groupId=i%2?'b':'a';
    oversized.groups[groupId].push({id:String(i),ts:i,source:'v.log',level:'log',groupId,eventType:'',message:'x'.repeat(100000)});
  }
  storage.set('__cb_rule_logs_by_group__',JSON.stringify(oversized));
  context=create();
  await context.__cbApplyNativeStore({blockedGroups:[{id:'a'},{id:'b'}]});
  assert(new TextEncoder().encode(storage.get('__cb_rule_logs_by_group__')).length<=2*1024*1024,'native total cap');
  const retained=[...(await get('a')).entries,...(await get('b')).entries];
  assert(retained.every(entry=>entry.ts>=10),'native cap evicts oldest timestamps across groups');
  const protectedBytes=JSON.stringify({version:99,groups:{a:[{message:'future'}]}});
  storage.set('__cb_rule_logs_by_group__',protectedBytes);
  context=create();
  assert.equal((await get('a')).ok,false,'future log schema is refused');
  assert.equal((await context.chrome.runtime.sendMessage({type:'clear-log-feed',groupId:'a'})).ok,false);
  await context.__cbApplyNativeRuleLog([log('a','do not overwrite future data')]);
  assert.equal(storage.get('__cb_rule_logs_by_group__'),protectedBytes,'future bytes survive read, Clear and new log');
  storage.set('__cb_rule_logs_by_group__','{broken');
  context=create();
  assert.equal((await get('a')).ok,false,'malformed saved logs are refused');
  assert.equal(storage.get('__cb_rule_logs_by_group__'),'{broken','malformed bytes are preserved');
  storage.set('__cb_rule_logs_by_group__',JSON.stringify({a:[{
    id:'alpha-entry',ts:1,source:'v.log',level:'log',groupId:'a',eventType:'',message:'legacy'
  }]}));
  context=create();
  assert.equal((await get('a')).entries[0].message,'legacy','pre-Beta unversioned logs import');
  assert.equal(JSON.parse(storage.get('__cb_rule_logs_by_group__')).version,1,'import writes versioned document');
  console.log('PASS native logs: restart, 200/group, 2 MiB oldest-first, Clear/deletion, alpha import and future/malformed refusal');
})().catch(error=>{console.error(error);process.exitCode=1});
