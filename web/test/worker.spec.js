import { describe, it, expect, vi, beforeEach } from 'vitest'

// worker.js drives everything through self.onmessage/postMessage and the
// transformers pipeline — mock both and exercise the message protocol.
const asr = vi.fn(async () => ({ text: '  hello world  ' }))
const pipeline = vi.fn(async () => asr)
vi.mock('@huggingface/transformers', () => ({ pipeline, env: {} }))

let posted
beforeEach(async () => {
  vi.clearAllMocks()
  posted = []
  globalThis.self = { postMessage: (m) => posted.push(m) }
  vi.resetModules()
  await import('../src/worker.js')
  await self.onmessage({ data: { type: 'load', model: 'm', device: 'wasm' } })
  posted.length = 0
})

describe('worker load', () => {
  const options = () => pipeline.mock.calls.at(-1)[2]

  it('wasm loads the 8-bit files', () => {
    expect(options()).toMatchObject({ dtype: 'q8', device: 'wasm' })
  })

  // The 8-bit files never finish an inference on WebGPU, so the encoder runs
  // there in 16-bit floats and the decoder stays on WASM.
  it('webgpu runs the 16-bit encoder on the GPU and the 8-bit decoder on wasm', async () => {
    await self.onmessage({ data: { type: 'load', model: 'm', device: 'webgpu' } })
    expect(options()).toMatchObject({
      dtype: { encoder_model: 'fp16', decoder_model_merged: 'q8' },
      device: { encoder_model: 'webgpu', decoder_model_merged: 'wasm' },
    })
    expect(posted[0]).toEqual({ type: 'ready' })
  })
})

describe('worker transcribe', () => {
  it('short clips stay on the fast path (no chunking opts)', async () => {
    await self.onmessage({ data: { type: 'transcribe', audio: new Float32Array(10 * 16000) } })
    expect(asr).toHaveBeenCalledWith(expect.anything(), {})
    expect(posted[0]).toMatchObject({ type: 'result', text: 'hello world' })
  })

  it('long clips chunk WITH timestamps — the merge drops seam sentences without them', async () => {
    await self.onmessage({ data: { type: 'transcribe', audio: new Float32Array(31 * 16000) } })
    expect(asr).toHaveBeenCalledWith(expect.anything(), {
      chunk_length_s: 30,
      stride_length_s: 5,
      return_timestamps: true,
    })
    expect(posted[0]).toMatchObject({ type: 'result', text: 'hello world' })
  })

  it('pipeline errors post an error message instead of hanging', async () => {
    asr.mockRejectedValueOnce(new Error('boom'))
    await self.onmessage({ data: { type: 'transcribe', audio: new Float32Array(16000) } })
    expect(posted[0]).toMatchObject({ type: 'error', message: 'boom' })
  })
})
