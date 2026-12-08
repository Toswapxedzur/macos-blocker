import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const context=vm.createContext({window:{}});
vm.runInContext(fs.readFileSync(new URL('../../Sources/VaultClassifierApp/WebAssets/notice-language.js',import.meta.url),'utf8'),context);
assert.match(fs.readFileSync(new URL('../../Sources/VaultClassifierApp/VaultClassifierViewModel+Backup.swift',import.meta.url),'utf8'),/backupNotice = destination\.map \{ "Content tagging snapshot created in /);
const catalog={
 'notice.field.1':'le nom',
 'notice.inputCheck':'Vérifiez {field}.',
 'notice.inputLimit':'{field} : {limit} caractères maximum.',
 'notice.providerProtocols.5':'Ce protocole exige une adresse.',
 'notice.providerProtocols.3':'Ce protocole exige {field}.',
 'notice.providerProtocols.1':'Le fournisseur a répondu HTTP {status}.',
 'notice.backupCreated':'Sauvegarde créée dans {folder}.',
 'notice.termLookupPending':'Recherche de « {subject} » en cours.',
};
const translate=(key,values={})=>(catalog[key]??key).replace(/\{([A-Za-z0-9_]+)\}/g,(_,name)=>String(values[name]??''));
const localize=text=>context.window.VaultNoticeLanguage(text,translate);
assert.equal(localize('Check the name and try again.'),'Vérifiez le nom.');
assert.equal(localize('Use at most 2048 characters for the name.'),'le nom : 2048 caractères maximum.');
assert.equal(localize('The provider protocol requires an endpoint.'),'Ce protocole exige une adresse.');
assert.equal(localize('The provider protocol requires apiVersion.'),'Ce protocole exige apiVersion.');
assert.equal(localize('The provider returned HTTP 429.'),'Le fournisseur a répondu HTTP 429.');
assert.equal(localize('Content tagging snapshot created in model-用户-01.'),'Sauvegarde créée dans model-用户-01.');
assert.equal(localize('Looking up “ユーザー”. It appears under Known terms when the lookup finishes.'),'Recherche de « ユーザー » en cours.');
for(const raw of ['Provider-specific error: secret-code-123','Check the name and try again. extra text','Taxonomy has a parent cycle at 私のタグ.','',null]) {
 assert.equal(localize(raw),String(raw??''));
}
assert.equal(context.window.VaultNoticeLanguage('Check the name and try again.',key=>key),'Check the name and try again.');
const providerDetails='HTTP 429; code: rate_limit_exceeded; request: req_fixture-123';
const providerCases=[
 ['chatGPTRateLimited','ChatGPT is temporarily rate limited.'],
 ['chatGPTUsageLimit','ChatGPT plan usage is unavailable or has reached its limit.'],
 ['chatGPTSignInRequired','Sign in to ChatGPT again.'],
 ['chatGPTAccessDenied','ChatGPT denied account access for this request.'],
 ['chatGPTRequestRejected','ChatGPT rejected this request.'],
 ['chatGPTServiceUnavailable','ChatGPT is temporarily unavailable.'],
];
for(const [key,prefix] of providerCases){
 catalog['notice.'+key]='Diagnostic traduit ({details})';
 assert.equal(localize(prefix+' ('+providerDetails+')'),'Diagnostic traduit ('+providerDetails+')');
}
const storageKeys=['saveFailure','packageUnavailable','accountingRequiresSave','releaseHistoryRequiresSave','savedDataUnverified'];
const localeRoot=new URL('../../../Sources/MacBlockerWebUI/WebAssets/translation/',import.meta.url);
const english=JSON.parse(fs.readFileSync(new URL('en.json',localeRoot),'utf8'));
for(const locale of ['en','ar','bn','de','es','fr','hi','id','it','ja','ko','nl','pa','pl','pt','ru','th','tr','vi','zh']){
 const messages=JSON.parse(fs.readFileSync(new URL(locale+'.json',localeRoot),'utf8'));
 for(const key of storageKeys){
  const catalogKey='classifier.notice.storage.'+key;
  assert.equal(context.window.VaultNoticeLanguage(english[catalogKey],key=>messages['classifier.'+key]??key),messages[catalogKey],locale+': '+key);
 }
 for(const raw of ['NSCocoaErrorDomain: 513 /private/fixture-用户.json','Provider-specific error: diagnostic-123',english['classifier.notice.storage.saveFailure']+' extra']){
  assert.equal(context.window.VaultNoticeLanguage(raw,key=>messages['classifier.'+key]??key),raw,locale+': unknown diagnostic unchanged');
 }
}
console.log('PASS native notice source, localization, field grammar, literal IDs, exact templates, unknown diagnostics and missing catalog fallback; six provider notices retain exact details; five storage reasons localize across20 fixed catalogs');
