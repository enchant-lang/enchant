// Web Audio transport for gaming.music phrases. Beat callbacks use audio time.
export class Ensemble {
  constructor(hit, context = new AudioContext()) {
    this.ctx = context
    this.hit = hit
    this.mix = context.createGain()
    this.mix.gain.value = .68
    const limiter = context.createDynamicsCompressor()
    limiter.threshold.value = -16
    limiter.ratio.value = 5
    this.mix.connect(limiter).connect(context.destination)
    this.delay = context.createDelay(2)
    const send = context.createGain()
    send.gain.value = .29
    const low = context.createBiquadFilter()
    low.frequency.value = 2500
    this.delay.connect(low).connect(send)
    send.connect(this.delay)
    send.connect(this.mix)
    this.room = context.createConvolver()
    const impulse = context.createBuffer(2, context.sampleRate * 2, context.sampleRate)
    for(let c=0;c<2;c++) {
      const data = impulse.getChannelData(c)
      for(let i=0;i<data.length;i++) data[i]=(Math.random()*2-1)*(1-i/data.length)**4
    }
    this.room.buffer=impulse
    const wet=context.createGain()
    wet.gain.value=.26
    this.room.connect(wet).connect(this.mix)
    this.noise=context.createBuffer(1,context.sampleRate,context.sampleRate)
    const n=this.noise.getChannelData(0)
    for(let i=0;i<n.length;i++) n[i]=Math.random()*2-1
    this.tick=0
    this.next=context.currentTime+.05
  }
  score(frame) {
    if(this.frame?.title!==frame.title) this.tick=0
    this.frame=frame
    this.unit=15/frame.bpm
    this.delay.delayTime.setTargetAtTime(3*this.unit,this.ctx.currentTime,.08)
    this.events=Array.from({length:frame.length},()=>[])
    for(const e of frame.notes) this.events[e[0]].push(e)
  }
  async play() {
    await this.ctx.resume()
    if(this.timer) return
    this.timer=setInterval(()=>this.schedule(),24)
    this.schedule()
  }
  pause() {
    clearInterval(this.timer)
    this.timer=null
    return this.ctx.suspend()
  }
  schedule() {
    const now=this.ctx.currentTime
    if(this.next<now) this.next=now+.015
    while(this.next<now+.14) {
      const i=this.tick%this.events.length
      const time=this.next+(i%2)*this.unit*this.frame.swing
      const events=this.events[i]
      for(const e of events) this.note(e,time)
      this.hit(i,time,events)
      this.next+=this.unit
      this.tick++
    }
  }
  note([,id,v,midi,length,velocity],t) {
    const c=this.ctx, env=c.createGain(), filter=c.createBiquadFilter()
    const pan=c.createStereoPanner()
    pan.pan.value=v===1 ? 0 : this.frame.points[id][0]*.35
    filter.connect(env).connect(pan).connect(this.mix)
    if(v===0||v===3) pan.connect(this.delay)
    if(v!==1 && v!==2) pan.connect(this.room)
    const hz=440*2**((midi-69)/12)
    const attack=[.009,.015,.003,.004,.32][v]
    const dur=length*this.unit
    const end=t+attack+dur+[.26,.06,.07,.55,1.15][v]
    const peak=[.095,.21,.34,.125,.052][v]*velocity
    env.gain.setValueAtTime(.0001,t)
    env.gain.linearRampToValueAtTime(peak,t+attack)
    env.gain.exponentialRampToValueAtTime(peak*(v===4||v===1?.68:.15),t+attack+dur)
    env.gain.exponentialRampToValueAtTime(.0001,end)
    function osc(type,f,detune=0,fall=0) {
      const o=c.createOscillator()
      o.type=type
      o.detune.value=detune
      o.frequency.setValueAtTime(f,t)
      if(fall) o.frequency.exponentialRampToValueAtTime(fall,t+.095)
      o.connect(filter)
      o.start(t)
      o.stop(end)
    }
    filter.frequency.setValueAtTime([3400,680,4200,5100,1250][v],t)
    if(v===2) {
      if(midi===36) osc('sine',153,0,46)
      else {
        filter.type='highpass'
        filter.frequency.setValueAtTime(midi===42?6500:1350,t)
        const noise=c.createBufferSource()
        noise.buffer=this.noise
        noise.connect(filter)
        noise.start(t,Math.random()*.3)
        noise.stop(end)
      }
    } else if(v===3) {
      osc('sine',hz)
      osc('triangle',hz*2,4)
    } else {
      filter.frequency.exponentialRampToValueAtTime([600,145,0,0,550][v],t+dur)
      osc(v===1?'sine':'sawtooth',hz,-4)
      osc(v===4?'sawtooth':'triangle',hz,5)
    }
  }
}

// Render from the same instruments and transport timing without a microphone.
export async function renderWav(frame) {
  const rate=44100, unit=15/frame.bpm
  const ctx=new OfflineAudioContext(2,Math.ceil((unit*frame.length+3)*rate),rate)
  const band=new Ensemble(()=>{},ctx)
  band.score(frame)
  // Schedule two bars at a time. Future nodes otherwise stay connected
  // throughout earlier sections and make offline mixing quadratic.
  const block=frame.steps*2
  let rendering
  for(let start=0;start<frame.length;start+=block){
    const end=Math.min(frame.length,start+block)
    for(let step=start;step<end;step++){
      for(const event of band.events[step]){
        band.note(event,.05+unit*(step+(step%2)*frame.swing))
      }
    }
    const boundary=end<frame.length?ctx.suspend(unit*end):null
    if(start===0) rendering=ctx.startRendering()
    else await ctx.resume()
    if(boundary) await boundary
  }
  const buffer=await rendering
  const channels=[buffer.getChannelData(0),buffer.getChannelData(1)]
  const bytes=new DataView(new ArrayBuffer(44+4*buffer.length))
  function label(offset,s){
    for(let i=0;i<s.length;i++) bytes.setUint8(offset+i,s.charCodeAt(i))
  }
  label(0,'RIFF')
  bytes.setUint32(4,bytes.byteLength-8,true)
  label(8,'WAVEfmt ')
  bytes.setUint32(16,16,true)
  bytes.setUint16(20,1,true)
  bytes.setUint16(22,2,true)
  bytes.setUint32(24,rate,true)
  bytes.setUint32(28,rate*4,true)
  bytes.setUint16(32,4,true)
  bytes.setUint16(34,16,true)
  label(36,'data')
  bytes.setUint32(40,bytes.byteLength-44,true)
  for(let i=0;i<buffer.length;i++){
    for(let ch=0;ch<2;ch++){
      bytes.setInt16(44+4*i+2*ch,32767*Math.max(-1,Math.min(1,channels[ch][i])),true)
    }
  }
  return new Blob([bytes],{type:'audio/wav'})
}
