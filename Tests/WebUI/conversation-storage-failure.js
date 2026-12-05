async function runConversationStorageFailureTests() {
  const results=[], check=(ok,label)=>{if(!ok)throw Error(label);results.push('PASS '+label);};
  const until=async fn=>{const end=performance.now()+5000;while(!fn()){if(performance.now()>end)throw Error('Timed out');await new Promise(r=>setTimeout(r,20));}};
  const input=document.getElementById('vaultConversationLimit'),error=document.getElementById('vaultConversationLimitError');
  check(!!input&&!!error,'conversation storage feedback uses the actual shared Settings');
  const original=window.__cbConversationSettings,calls=[];let status={ok:false},set={ok:false};
  window.__cbConversationSettings=async(action,value)=>{calls.push({action,value});return action==='status'?status:set;};
  const open=()=>document.getElementById('settingsButton').click();
  const close=async()=>{document.getElementById('settingsCloseButton').click();await new Promise(r=>setTimeout(r,0));};
  const change=value=>{input.value=String(value);input.dispatchEvent(new Event('change',{bubbles:true}));};
  try{
    open();await until(()=>!error.hidden);
    check(input.value===''&&error.getAttribute('role')==='alert'&&input.getAttribute('aria-invalid')==='true','unreadable limit is empty with visible announced feedback');
    check(error.textContent.includes('Could not read or save')&&!/\/Users\/|settings\.json/.test(error.textContent),'storage feedback does not expose private paths');
    let mutations=0;const observer=new MutationObserver(rows=>mutations+=rows.length);observer.observe(error,{attributes:true,childList:true,subtree:true});
    await close();open();await new Promise(r=>setTimeout(r,40));observer.disconnect();
    check(mutations===0,'unchanged failure does not repeat the alert mutation');
    await close();status={ok:true,limitMB:1024};open();await until(()=>error.hidden&&input.value==='1024');
    check(input.getAttribute('aria-invalid')==='false'&&!input.hasAttribute('aria-describedby'),'healthy read clears both visible and accessible failure state');
    change(37);await until(()=>!error.hidden&&input.value==='1024');
    check(!error.hidden,'healthy readback cannot hide a failed save');
    set={ok:true,limitMB:37};change(37);await until(()=>error.hidden&&input.value==='37');
    check(calls.some(x=>x.action==='set'&&x.value===37),'explicit successful retry saves the requested limit and clears failure');
    let resolveWrite;
    window.__cbConversationSettings=(action,value)=>action==='set'?new Promise(r=>resolveWrite=r):Promise.resolve({ok:true,limitMB:37});
    change(9);await until(()=>typeof resolveWrite==='function');
    await close();open();await until(()=>input.value==='37'&&error.hidden);
    resolveWrite({ok:false});await until(()=>!error.hidden);
    check(!error.hidden,'closing and reopening Settings cannot acknowledge a pending failed save');
    window.__cbConversationSettings=async(action,value)=>({ok:true,limitMB:action==='set'?value:37});
    change(8);await until(()=>error.hidden&&input.value==='8');
    check(error.hidden,'successful explicit retry after reopening clears failed-save feedback');
    await close();let resolveStatus;
    window.__cbConversationSettings=(action,value)=>action==='status'?new Promise(r=>resolveStatus=r):Promise.resolve({ok:true,limitMB:value});
    open();await until(()=>typeof resolveStatus==='function');change(7);await until(()=>input.value==='7'&&error.hidden);
    resolveStatus({ok:true,limitMB:1024});await new Promise(r=>setTimeout(r,40));
    check(input.value==='7','older status cannot overwrite a newer successful edit');
    await close();window.__cbConversationSettings=()=>Promise.reject(Error('private fixture failure'));
    open();await until(()=>!error.hidden&&input.value==='');
    check(!error.textContent.includes('private fixture failure'),'bridge rejection uses the localized recovery message');
    for(const locale of Object.keys(getAvailableLanguages())){
      await setLanguage(locale);
      const catalog=await VaultLoadMessages(locale);
      check(error.textContent===catalog['settings.conversationStorageUnavailable'],locale+': conversation storage failure is localized');
    }
    await setLanguage('en');
    await close();window.__cbConversationSettings=original;
    return results;
  } finally {window.__cbConversationSettings=original;window.VaultSettings.close();}
}
