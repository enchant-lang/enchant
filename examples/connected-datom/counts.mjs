// Identical page format in browser, worker, and Node. The sender must
// authenticate the expected digest separately from the page transport.
export async function counts(bytes, expected, gpu) {
  const hash = await crypto.subtle.digest('SHA-256', bytes)
  const digest = [...new Uint8Array(hash)].map(x => x.toString(16).padStart(2, '0')).join('')
  if (digest !== expected) throw Error('wrong page')
  const view = new DataView(bytes)
  const n = view.getUint32(4, true), groups = view.getUint32(8, true)
  if (view.getUint32(0) !== 0x45434731 || n > 4096 || !groups || groups > n ||
      bytes.byteLength !== 12 + 4 * n) throw Error('invalid group column')
  const codes = Uint32Array.from({length:n}, (_,i) => view.getUint32(12+4*i, true))
  if (codes.some(i => i >= groups)) throw Error('unknown group')
  if (!gpu) {
    const bins = new Uint32Array(groups)
    for (const i of codes) bins[i]++
    return [...bins]
  }
  const adapter = await gpu.requestAdapter()
  if (!adapter) throw Error('no WebGPU adapter')
  const device = await adapter.requestDevice()
  try {
    const U = GPUBufferUsage
    const buffer = (size, usage) => device.createBuffer({size, usage})
    const input = buffer(codes.byteLength, U.STORAGE | U.COPY_DST)
    const output = buffer(groups*4, U.STORAGE | U.COPY_SRC)
    const read = buffer(groups*4, U.MAP_READ | U.COPY_DST)
    device.queue.writeBuffer(input, 0, codes)
    const module = device.createShaderModule({code:`
      @group(0) @binding(0) var<storage,read> ids: array<u32>;
      @group(0) @binding(1) var<storage,read_write> bins: array<atomic<u32>>;
      @compute @workgroup_size(64)
      fn main(@builtin(global_invocation_id) tid: vec3<u32>) {
        if (tid.x < arrayLength(&ids)) { atomicAdd(&bins[ids[tid.x]], 1u); }
      }`})
    const pipeline = await device.createComputePipelineAsync({layout:'auto',compute:{module,entryPoint:'main'}})
    const group = device.createBindGroup({layout:pipeline.getBindGroupLayout(0),
      entries:[input,output].map((buffer,binding)=>({binding,resource:{buffer}}))})
    const cmd = device.createCommandEncoder()
    const pass = cmd.beginComputePass()
    pass.setPipeline(pipeline)
    pass.setBindGroup(0,group)
    pass.dispatchWorkgroups(Math.ceil(n/64))
    pass.end()
    cmd.copyBufferToBuffer(output,0,read,0,groups*4)
    device.queue.submit([cmd.finish()])
    await read.mapAsync(GPUMapMode.READ)
    return {bins:[...new Uint32Array(read.getMappedRange())], vendor:adapter.info.vendor,
            architecture:adapter.info.architecture, fallback:adapter.info.isFallbackAdapter}
  } finally { device.destroy() }
}
