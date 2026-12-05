import fs from 'node:fs/promises';
import path from 'node:path';
import {randomUUID} from 'node:crypto';

// The operator opens one reported localhost page in the existing main browser.
// Its same-origin fixture frames share that profile; this module launches no
// browser, persistent context, account or profile. Storage is fixture-local RAM.
export async function createExistingMainSession(repo, env = process.env) {
  const token = randomUUID();
  const scriptPath = env.UI_TEST_SCRIPT ? path.resolve(repo, env.UI_TEST_SCRIPT) : null;
  if (scriptPath && !scriptPath.startsWith(repo + path.sep)) throw Error('Test script is outside the fixture repository');
  const script = scriptPath ? await fs.readFile(scriptPath, 'utf8') : null;
  const width = Number(env.UI_WIDTH) || 1280, height = Number(env.UI_HEIGHT) || 1000;
  const phases = [
    {page:env.UI_TEST_PAGE || '/classifier/Tests/WebUI/autosave.html', width, height,
      ready:env.UI_READY_EXPRESSION || 'typeof runAutosaveTests === "function"',
      expression:env.UI_TEST_EXPRESSION || (script ? 'runBoundedListTests()' : 'runAutosaveTests()'), script:!!script},
    {page:'/classifier/Tests/WebUI/activity.html', width:720, height:1000,
      ready:'typeof runActivityTests === "function"', expression:'runActivityTests()', script:false}
  ];
  const encode = value => JSON.stringify(value).replaceAll('<', '\\u003c');
  const initial = env.UI_INITIAL_STORAGE ? JSON.parse(env.UI_INITIAL_STORAGE) : null;
  const initialize = `<script>(function(){
    for(const name of ['localStorage','sessionStorage']) {
      const values=new Map();
      Object.defineProperty(window,name,{value:{getItem:k=>values.has(String(k))?values.get(String(k)):null,
        setItem:(k,v)=>values.set(String(k),String(v)),removeItem:k=>values.delete(String(k)),clear:()=>values.clear(),
        key:i=>[...values.keys()][i]??null,get length(){return values.size}}});
    }
    window.__existingMainErrors=[];
    addEventListener('error',e=>{if(e.message)__existingMainErrors.push(e.message);});
    addEventListener('unhandledrejection',e=>__existingMainErrors.push(String(e.reason?.message||e.reason)));
    const storage=${encode(initial)};
    if(storage){for(const [key,value]of Object.entries(storage))localStorage.setItem(key,value);
      window.__INTEGRATION_INITIAL_STORAGE=storage;
      window.__INTEGRATION_EXPECTED_LANGUAGE=${encode(env.UI_EXPECTED_LANGUAGE || 'en')};
      window.__INTEGRATION_EXPECTED_PROGRAM=${encode(env.UI_EXPECTED_PROGRAM || 'macapp')};}
  })();</script>`;
  let finish, submitted = false;
  const completion = new Promise(resolve => { finish = resolve; });
  const html = `<!doctype html><meta charset="utf-8"><title>Existing main browser UI tests</title>
    <style>body{margin:12px;font:14px system-ui;color:#1f2937}iframe{display:block;border:0}pre{white-space:pre-wrap}</style>
    <h1>Existing main browser UI tests</h1><pre id="result">Running…</pre><iframe id="fixture"></iframe><script>
    (async()=>{const phases=${encode(phases)}, results=[],frame=document.getElementById('fixture');let answer;
      try{for(const [index,phase]of phases.entries()){
        frame.style.width=phase.width+'px';frame.style.height=phase.height+'px';
        await new Promise((resolve,reject)=>{frame.onload=resolve;frame.onerror=reject;frame.src=phase.page;});
        const w=frame.contentWindow,deadline=Date.now()+10000;
        while(!w.eval(phase.ready)){if(Date.now()>deadline)throw Error('Fixture did not become ready');await new Promise(r=>setTimeout(r,25));}
        if(phase.script){const tag=w.document.createElement('script');tag.src='/__existing_main_script';
          await new Promise((resolve,reject)=>{tag.onload=resolve;tag.onerror=reject;w.document.head.append(tag);});}
        const rows=await w.eval(phase.expression);
        if(!Array.isArray(rows)||!rows.length||rows.some(x=>typeof x!=='string'||!x.startsWith('PASS ')))throw Error('Invalid test result');
        if(w.__existingMainErrors.length)throw Error(w.__existingMainErrors.join('; '));
        results.push({index,page:phase.page,width:w.innerWidth,height:w.innerHeight,rows});
        document.getElementById('result').textContent=results.flatMap(p=>p.rows).join('\\n');
      }answer={ok:true,results,userAgent:navigator.userAgent};}
      catch(error){answer={ok:false,error:String(error.message||error),results};}
      document.getElementById('result').textContent=(answer.ok?'RESULT PASS':'RESULT FAIL: '+answer.error)+'\\n'+results.flatMap(p=>p.rows).join('\\n');
      await fetch('/__existing_main_result/${token}',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(answer)});
    })();</script>`;
  return {
    initializeHTML(body) { return Buffer.from(body.toString().replace(/<script\b/i, initialize + '<script')); },
    async handle(req, res) {
      const pathname = new URL(req.url, 'http://localhost').pathname;
      if (req.method === 'GET' && pathname === '/__existing_main') {
        res.setHeader('Content-Type','text/html; charset=utf-8');res.setHeader('Cache-Control','no-store');res.end(html);return true;
      }
      if (req.method === 'GET' && pathname === '/__existing_main_script' && script !== null) {
        res.setHeader('Content-Type','text/javascript; charset=utf-8');res.end(script);return true;
      }
      if (pathname !== '/__existing_main_result/' + token) return false;
      if (req.method !== 'POST' || req.headers['content-type'] !== 'application/json' || submitted) {
        res.writeHead(400);res.end();return true;
      }
      const chunks=[];let length=0;
      for await(const chunk of req){length+=chunk.length;if(length>1_048_576){res.writeHead(413);res.end();return true;}chunks.push(chunk);}
      try {const answer=JSON.parse(Buffer.concat(chunks).toString());submitted=true;res.end('Observed');finish(answer);}
      catch {res.writeHead(400);res.end();}
      return true;
    },
    async run(origin) {
      console.log('OPEN_EXISTING_MAIN_BROWSER ' + origin + '/__existing_main');
      console.log('Reuse the existing main profile; no browser or profile is launched by this runner.');
      let timeout;
      try {
        const answer=await Promise.race([completion,new Promise((_,reject)=>{timeout=setTimeout(()=>reject(Error('Existing main browser fixture deadline expired')),120000);})]);
        if(answer.ok!==true)throw Error(answer.error || 'Existing main browser tests failed');
        if(!Array.isArray(answer.results)||answer.results.length!==phases.length)throw Error('Missing fixture phase');
        for(const [index,result]of answer.results.entries()){
          const expected=phases[index];
          if(result.index!==index||result.page!==expected.page||result.width!==expected.width||result.height!==expected.height
            ||!Array.isArray(result.rows)||!result.rows.length||result.rows.some(row=>typeof row!=='string'||!row.startsWith('PASS ')))throw Error('Invalid fixture phase');
          for(const row of result.rows)console.log(row);
        }
        console.log('BROWSER_MODE existing-main; BROWSER_LAUNCHED false');
      } finally {clearTimeout(timeout);}
    }
  };
}
