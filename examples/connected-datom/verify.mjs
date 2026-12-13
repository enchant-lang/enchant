import { spawn, execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { once } from 'node:events'
import assert from 'node:assert/strict'
import { counts } from './counts.mjs'

const [digest, page] = execFileSync('./bin/ec',['run','examples/connected-datom/export.ec'],{encoding:'utf8'}).trim().split(/\s+/)
const bytes = Uint8Array.from(Buffer.from(page,'base64')).buffer
assert.deepEqual(await counts(bytes,digest),[1,2])
await assert.rejects(counts(bytes,'bad digest'))
console.log('Node',digest,[1,2])
const dir = mkdtempSync(tmpdir()+'/ec-browser-')
const chrome = spawn('chromium',['--headless','--no-first-run','--disable-background-networking',
  '--user-data-dir='+dir,'--remote-debugging-pipe','--enable-unsafe-webgpu','--enable-features=Vulkan','--use-angle=vulkan','--enable-webgpu-developer-features',
  'about:blank'],{stdio:['ignore','ignore','pipe','pipe','pipe']})
chrome.stderr.on('data', x=>{if(process.env.VERBOSE)process.stderr.write(x)})
let rest='', next=0
const waiting=new Map()
chrome.stdio[4].on('data', data=>{
  const parts=(rest+data.toString()).split('\0')
  rest=parts.pop()
  for(const s of parts) {
    const msg=JSON.parse(s)
    waiting.get(msg.id)?.(msg)
    waiting.delete(msg.id)
  }
})
function send(method,params={},sessionId) {
  const id=++next
  return new Promise((resolve,reject)=>{
    const timer=setTimeout(()=>reject(Error(method+' timeout')),20000)
    waiting.set(id,m=>{clearTimeout(timer);m.error?reject(Error(m.error.message)):resolve(m.result)})
    chrome.stdio[3].write(JSON.stringify({id,method,params,sessionId})+'\0')
  })
}
try {
  const {targetId}=await send('Target.createTarget',{url:new URL('counts.mjs',import.meta.url).href})
  const {sessionId}=await send('Target.attachToTarget',{targetId,flatten:true})
  await new Promise(r=>setTimeout(r,500))
  const {result,exceptionDetails}=await send('Runtime.evaluate',{expression:`
    (async()=>{
      const run = ${counts.toString()}
      const bytes=Uint8Array.from(atob('${page}'), x=>x.charCodeAt(0)).buffer
      const cpu=await run(bytes,'${digest}')
      if(!navigator.gpu) return {cpu}
      return {cpu, gpu:await run(bytes,'${digest}',navigator.gpu)}
    })()`,awaitPromise:true,returnByValue:true},sessionId)
  if(exceptionDetails) throw Error(exceptionDetails.exception.description)
  console.log('Chromium',result.value)
  assert.deepEqual(result.value.cpu,[1,2])
  assert.deepEqual(result.value.gpu?.bins,[1,2])
} finally {
  if(chrome.exitCode===null) {
    const done=once(chrome,'exit')
    const kill=setTimeout(()=>chrome.kill(),3000)
    await send('Browser.close').catch(()=>{})
    await done
    clearTimeout(kill)
  }
  rmSync(dir,{recursive:true,force:true,maxRetries:10,retryDelay:200})
}
