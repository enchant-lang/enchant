// Optional browser integration check. Run against a local Noctiluca server.
const { chromium } = require('playwright')
const assert = require('node:assert/strict')
const fs = require('node:fs/promises')

async function test() {
  const browser = await chromium.launch({
    executablePath: process.env.CHROMIUM,
    args: ['--enable-unsafe-swiftshader']
  })
  try {
    const page = await browser.newPage({viewport: {width:1280,height:800}, reducedMotion:process.env.SOFTWARE_RENDER ? 'reduce' : 'no-preference'})
    const errors = []
    page.on('pageerror', e=>console.error(e.message) || errors.push(e.message))
    page.on('console', m=>{if(m.type()==="error"){console.error(m.text());errors.push(m.text())}})
    page.setDefaultTimeout(90000)
    await page.addInitScript(()=>{
      if (!sessionStorage.getItem('noctiluca-v1'))
        sessionStorage.setItem('noctiluca-v1','[0,0,[]]')
    })
    await page.goto('http://127.0.0.1:'+(process.env.ENCHANT_PORT||4097))
    await page.waitForSelector('#sites button')
    await page.click('#play')
    await page.waitForTimeout(400)
    await page.click('#play')
    await page.click('[data-id="2"]')
    await page.waitForFunction(()=>document.querySelector('#hint').textContent.startsWith('3 '))
    await page.click('#undo')
    await page.waitForSelector('[data-id="2"]')
    for (const cells of [[2,3,5,6],[1,7,8,9],[2,10,11,12]]) {
      for (const [i,id] of cells.entries()) {
        await page.keyboard.press(String(i+1))
        await page.click('[data-id="'+id+'"]')
        await page.waitForSelector('[data-id="'+id+'"]',{state:'detached'})
      }
      assert.equal(await page.innerText('#play'),'▶ Play')
      await page.click('#tide')
      await page.waitForSelector('dialog[open]')
      console.log(await page.innerText('#power'), await page.innerText('h2'))
      await page.locator('dialog button').first().click()
    }
    assert.match(await page.innerText('#power'),/^42 /)
    await page.reload()
    await page.waitForSelector('dialog[open]')
    assert.equal(await page.innerText('h2'),'The lagoon sings')
    await page.locator('dialog button').first().click()
    await page.click('#play')
    await page.waitForTimeout(600)
    const dir=process.env.RENDERS
    if(dir) await page.screenshot({path:dir+'/garden.png'})
    for(const track of [0,4]){
      if(track){
        await page.selectOption('#tracks',String(track))
        await page.waitForSelector('dialog[open]')
        await page.locator('dialog button').first().click()
      }
      console.log("exporting",track);const pending=page.waitForEvent('download')
      await page.click('#save')
      const file=await pending
      const wav=await fs.readFile(await file.path())
      assert.equal(wav.toString('ascii',0,4),'RIFF')
      let peak=0, energy=0
      for(let i=44;i<wav.length;i+=2){
        const x=wav.readInt16LE(i)/32768
        peak=Math.max(peak,Math.abs(x))
        energy+=x*x
      }
      const rms=Math.sqrt(energy*2/(wav.length-44))
      console.log(file.suggestedFilename(), {peak,rms,seconds:(wav.length-44)/176400})
      assert.ok(peak<.999 && rms>.005)
      if(dir) await file.saveAs(dir+'/'+track+'.wav')
    }
    await page.setViewportSize({width:390,height:844})
    if(dir) await page.screenshot({path:dir+'/portrait.png'})
    assert.deepEqual(errors,[])
  } finally { await browser.close() }
}
test().catch(e=>{console.error(e);process.exitCode=1})
