import {water} from './water.js'
import {Ensemble,renderWav} from './sound.js'

const $=id=>document.getElementById(id)
const c=$('world').getContext('2d'), TAU=Math.PI*2
const colors=['#76f5df','#bd9dff','#ff806e','#ffd865','#fff3ad']
const names=['Wisp','Root','Crab','Chime','Heart']
const roles=['Arpeggio','Bass','Drums','Bells']
let frame, choice=1, busy=false, audio, points=[], size, selected=-1, paintSea
let run=[Math.floor(Math.random()*100000),0,[]]
const hits=new Map(), queue=[]
const buttons=[]
const image=new Image()
image.src='/lagoon.png'
image.onload=()=>{
  if(matchMedia('(prefers-reduced-motion: reduce)').matches) return
  const sea=$('sea')
  if(sea.getContext('webgl2',{alpha:false,antialias:false})) {
    paintSea=water(sea,image)
    sea.hidden=false
  }
}
function ellipse(ctx,x,y,w,h,fill,line,width=1) {
  ctx.beginPath()
  ctx.ellipse(x,y,w,h,0,0,TAU)
  if(fill){ctx.fillStyle=fill;ctx.fill()}
  if(line){ctx.lineWidth=width;ctx.strokeStyle=line;ctx.stroke()}
}
function glow(ctx,r,color) {
  const g=ctx.createRadialGradient(0,0,0,0,0,r)
  g.addColorStop(0,color+'aa')
  g.addColorStop(1,color+'00')
  ellipse(ctx,0,0,r,r,g)
}
// Each species has a different silhouette, articulated petals and a sleeping face.
function spirit(ctx,v,r,t,beat) {
  ctx.save()
  const color=colors[v], scale=r*(1+beat*.14)/36
  ctx.scale(scale,scale)
  glow(ctx,54,color)
  ctx.translate(0,-2+Math.sin(t*2)*2)
  const petals=[5,3,6,4,9][v]
  for(let j=0;j<petals;j++){
    ctx.save()
    ctx.rotate(j*TAU/petals+.08*Math.sin(t+j)+(v===2?.52:0))
    const g=ctx.createLinearGradient(0,-34,0,-8)
    g.addColorStop(0,'#fffad9')
    g.addColorStop(.32,color)
    g.addColorStop(1,['#008977','#643499','#bd3b35','#b56f1d','#ed8524'][v])
    if(v===2) {
      ellipse(ctx,0,-21,4,10,g,'#71233a')
      if(j===0||j===5) ellipse(ctx,0,-30,8,8,g)
    } else {
      ctx.beginPath()
      ctx.moveTo(0,-7)
      const w=[16,24,0,11,13][v]
      ctx.bezierCurveTo(-w,-16,-w*.57,-27,0,-34)
      ctx.bezierCurveTo(w*.57,-27,w,-16,0,-7)
      ctx.fillStyle=g
      ctx.fill()
      ctx.strokeStyle='#fff6ce99'
      ctx.lineWidth=1
      ctx.stroke()
      ellipse(ctx,0,-24,1.3,3,'#fffcd7')
    }
    ctx.restore()
  }
  const face=ctx.createRadialGradient(-4,-8,1,0,0,18)
  face.addColorStop(0,'#fff')
  face.addColorStop(.5,color)
  face.addColorStop(1,'#473456')
  ellipse(ctx,0,0,v===2?21:16,16,face,'#fff2ca',1.4)
  for(const x of [-6,6]) ellipse(ctx,x,1,2.2,Math.cos(t*1.6)>.985?.6:3.7,'#152639')
  ellipse(ctx,0,-8,2,2,'#fff')
  ctx.restore()
}
function choose(v) {
  choice=v
  buttons.forEach((b,i)=>b.setAttribute('aria-pressed',i===v))
  if(frame) hint()
}
for(let v=0;v<4;v++){
  const b=document.createElement('button')
  b.className='voice'
  b.style.setProperty('--color',colors[v])
  b.innerHTML='<canvas width="110" height="110" style="max-width:55px;max-height:55px"></canvas><span><b>'+names[v]+'</b><small>'+roles[v]+'</small></span>'
  const icon=b.firstChild.getContext('2d')
  icon.translate(55,55)
  spirit(icon,v,45,1,0)
  b.onclick=()=>choose(v)
  buttons.push(b)
  $('undo').before(b)
}
choose(1)

function layout(){
  const w=innerWidth,h=innerHeight,d=Math.min(devicePixelRatio,2)
  $('world').width=w*d
  $('world').height=h*d
  c.setTransform(d,0,0,d,0,0)
  $('sea').width=Math.min(w,1600)
  $('sea').height=Math.round($('sea').width*h/w)
  if(!frame) return
  const top=h<=440?52:w<=650?149:h<=620?58:110
  const bottom=h<=440?88:h<=620?140:195
  size=Math.max(26,Math.min(w/(w<=650?5.15:7.4),(h-top-bottom)/3.98))
  points=frame.points.map(([x,y])=>[w/2+x*size,(h+top-bottom)/2+y*size*.9])
  for(const b of $('sites').children){
    const [x,y]=points[b.dataset.id]
    Object.assign(b.style,{left:x+'px',top:y+'px',width:size*.72+'px',height:size*.68+'px'})
  }
}
window.onresize=layout
layout()
function hint(){
  $('hint').textContent=frame.moves?
    frame.moves+' seeds left · Plant '+names[choice]+' on a +  ·  ✦ adds 3 harmony':
    frame.power>=frame.target?'The lagoon is in tune.':'Below target · Undo and link unlike voices.'
}
function panel(title,copy,options){
  const p=$('panel')
  p.innerHTML='<small>Lagoon '+run[0]+'</small><h2>'+title+'</h2><p>'+copy+'</p>'
  for(const [label,action] of options){
    const b=document.createElement('button')
    b.textContent=label
    b.onclick=()=>{p.close();action()}
    p.append(b)
  }
  p.showModal()
}
function reset(seed){return update([seed,run[1],[]])}
function newRun(){return reset(Math.floor(Math.random()*100000))}
$('help').onclick=()=>panel('Tend the lagoon',
  'Plant four seeds each tide. Each connected spirit gives 1 harmony. Each link between different voices adds 1 more. Gold stars give 3 extra. Reach the target three times to win.<br><br>Red crosses wash away after the tide. Stranded flowers fall silent. Reconnect them to wake them. Your chosen gifts stack.<br><br>High ground raises melodic voices. Each site shifts the rhythm. Choose a score above or press Space to pause. Use 1–4 to select and Z to undo.',
  [['Return',()=>{}],['New lagoon',newRun]])
function outcome(){
  if(frame.status==='gift') panel('Choose a blessing',
    'Red crosses will wash away. Choose a voice to earn +1 harmony for each connected spirit of its kind on every future tide.',
    names.slice(0,4).map((name,i)=>[name,()=>act(-1,i)]))
  else if(frame.status!=='grow') panel(frame.status==='won'?'The lagoon sings':'The tide recedes',
    frame.power+' harmony · '+frame.title+'<br>Keep listening or begin another garden.',
    [['Listen',()=>{}],['Retry',()=>reset(run[0])],['New lagoon',newRun]])
}
function render(){
  $('stage').textContent='Tide '+(frame.stage+1)+' / 3'
  $('power').textContent=frame.power+' / '+frame.target+' harmony'
  $('fill').style.width=Math.min(100,frame.power/frame.target*100)+'%'
  $('tracks').replaceChildren(...frame.titles.map((title,i)=>new Option(title,i)))
  $('tracks').value=run[1]
  $('undo').disabled=!run[2].length||frame.status!=='grow'
  $('tide').hidden=!!frame.moves
  $('tide').textContent=frame.status==='grow'?'Call the tide':frame.status==='gift'?'Choose a blessing':'Run summary'
  buttons.forEach((b,i)=>{
    const n=frame.blessings.filter(v=>v===i).length
    b.querySelector('b').textContent=names[i]+(n?' +'+n:'')
  })
  $('sites').replaceChildren()
  selected=-1
  if(frame.moves) for(const id of frame.open){
    const b=document.createElement('button')
    b.dataset.id=id
    b.setAttribute('aria-label','Plant at '+id+(frame.gold.includes(id)?' gold':''))
    b.onclick=()=>{if(!audio) listen();act(id,choice)}
    b.onpointerenter=()=>{
      selected=id
      const gain=frame.gains[id][choice]
      $('hint').textContent=names[choice]+' · +'+gain+' harmony'+(frame.storm.includes(id)&&frame.stage<2?' · Washes away next tide':'')
    }
    b.onpointerleave=()=>{selected=-1;hint()}
    $('sites').append(b)
  }
  hint()
  layout()
  outcome()
}
async function update(next){
  if(busy) return
  busy=true
  try {
    const response=await fetch('/frame',{method:'POST',body:JSON.stringify(next)})
    if(!response.ok) throw Error('Garden unavailable')
    frame=await response.json()
    run=next
    try { sessionStorage.setItem("noctiluca-v1",JSON.stringify(run)) } catch {}
    audio?.score(frame)
    render()
  } catch(e) {
    $('hint').textContent='Could not update the lagoon. Check the Enchant server.'
    console.error(e)
  } finally {busy=false}
}
function act(id,v){return update([run[0],run[1],[...run[2],[id,v]]])}
$('tide').onclick=()=>frame.status==='grow'?act(-2,0):outcome()
$('undo').onclick=()=>update([run[0],run[1],run[2].slice(0,-1)])
$('tracks').onchange=e=>{if(!audio) listen();update([run[0],+e.target.value,run[2]])}
function listen(){
  if(!audio) {
    audio=new Ensemble((i,time,events)=>queue.push({time,events}))
    audio.score(frame)
  }
  audio.play()
  $('play').textContent='Ⅱ Pause'
}
$('play').onclick=()=>{
  if(audio?.timer){audio.pause();$('play').textContent='▶ Play'}
  else if(frame) listen()
}
window.onkeydown=e=>{
  if($('panel').open||e.target.tagName==='SELECT') return
  if('1234'.includes(e.key)) choose(+e.key-1)
  if(e.key==='z') $('undo').click()
  if(e.code==='Space'){e.preventDefault();$('play').click()}
}
function draw(ms){
  requestAnimationFrame(draw)
  if(!frame) return
  const t=ms/1000
  while(queue.length&&queue[0].time<=audio.ctx.currentTime)
    for(const [,id] of queue.shift().events) hits.set(id,t)
  const rings=[]
  for(const [id,last] of hits) if(t-last<1) rings.push([points[id][0]/innerWidth,points[id][1]/innerHeight,t-last,1])
  if(paintSea) paintSea(t,rings)
  c.clearRect(0,0,innerWidth,innerHeight)
  for(const [a,b] of frame.links){
    const [x,y]=points[a],[u,v]=points[b]
    const lit=frame.board[a]!==frame.board[b]
    c.beginPath()
    c.moveTo(x,y)
    c.lineTo(u,v)
    c.lineWidth=lit?2:1
    c.strokeStyle=lit?'#ffdf8fbf':'#98dddf66'
    c.stroke()
    const f=(t*.6+a*.17)%1
    if(lit) ellipse(c,x+(u-x)*f,y+(v-y)*f,2,2,'#fffbd0')
  }
  points.forEach(([x,y],i)=>{
    const v=frame.board[i],active=frame.lit.includes(i),gold=frame.gold.includes(i)
    const open=frame.open.includes(i)&&frame.moves
    const beat=Math.max(0,1-(t-(hits.get(i)??-10))*2.7)
    const r=size*(i===0?.44:.34)
    c.save()
    c.translate(x,y)
    if(v>=0){
      if(!active) c.globalAlpha=.4
      ellipse(c,0,6,r*1.12,r*.86,'#01192399')
      ellipse(c,0,0,r*1.08,r*.85,'#12504b','#75c6a6',1.5)
      ellipse(c,0,0,r*.98,r*.78,'#103b44','#e7c57b99')
      if(beat) ellipse(c,0,0,r*(2-beat),r*(2-beat)*.81,null,colors[v]+Math.floor(beat*210).toString(16).padStart(2,'0'),1.6)
      spirit(c,v,r,t+i,beat)
    } else {
      const k=open?.73:.44
      const tint=gold?'#ffda79':open?'#99eadd':'#81c7c366'
      if(i===selected) glow(c,r*1.7,colors[choice])
      if(gold) glow(c,r*1.28,'#e59539')
      ellipse(c,0,0,r*k,r*k*.85,'#052835aa',tint,open?1.6:1)
      if(open){
        c.font='normal '+Math.max(16,r*.7)+'px Georgia'
        c.textAlign='center'
        c.textBaseline='middle'
        c.fillStyle=tint
        c.fillText('+',0,1)
      }
    }
    if(gold||frame.stage<2&&frame.storm.includes(i)){
      c.font='bold '+Math.max(15,r*.51)+'px Georgia'
      c.textAlign='center'
      c.fillStyle=gold?'#ffdd79':'#ff8879'
      c.fillText(gold?'✦':'×',r*.72,-r*.56)
    }
    c.restore()
  })
  for(let i=0;i<85;i++){
    const x=(i*367.31)%innerWidth+Math.sin(t*.6+i)*14
    const y=(i*151.17-t*6%innerHeight+innerHeight)%innerHeight
    c.globalAlpha=.42+.38*Math.sin(i+t*1.6)
    ellipse(c,x,y,1.6,1.6,i%2?'#ffe690':'#aefff0')
  }
  c.globalAlpha=1
}
$('save').onclick=async()=>{
  if(!frame) return
  const snapshot=frame
  $('save').disabled=true
  $('save').textContent='…'
  try {
    const link=document.createElement('a')
    link.href=URL.createObjectURL(await renderWav(snapshot))
    link.download='Noctiluca - '+snapshot.title+' - '+snapshot.seed+'.wav'
    link.click()
    setTimeout(()=>URL.revokeObjectURL(link.href),30000)
  } catch(e){
    $('hint').textContent='Audio export failed. Try closing other tabs.'
    console.error(e)
  } finally {
    $('save').disabled=false
    $('save').textContent='⇩'
  }
}
try { run=JSON.parse(sessionStorage.getItem("noctiluca-v1"))??run } catch {}
update(run)
requestAnimationFrame(draw)
