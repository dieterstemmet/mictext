import { pipeline, env } from '@huggingface/transformers'

let asr = null

// Which model files load, and where each runs. The 8-bit (q8) files never
// finish an inference on WebGPU: the decoder hangs and the encoder returns
// noise. On WebGPU the encoder therefore runs in 16-bit floats, and the
// decoder stays 8-bit on WASM. The encoder is most of the work, and this
// pair downloads 47 MB against 41 MB for the all-8-bit pair WASM uses.
const BACKENDS = {
  webgpu: {
    dtype: { encoder_model: 'fp16', decoder_model_merged: 'q8' },
    device: { encoder_model: 'webgpu', decoder_model_merged: 'wasm' },
  },
  wasm: { dtype: 'q8', device: 'wasm' },
}

self.onmessage = async ({ data }) => {
  try {
    if (data.type === 'load') {
      if (data.modelBaseUrl) {
        env.allowRemoteModels = false
        env.localModelPath = data.modelBaseUrl
      }
      asr = await pipeline('automatic-speech-recognition', data.model, {
        ...BACKENDS[data.device], // 'webgpu' | 'wasm'
        progress_callback: (p) => self.postMessage({ type: 'progress', progress: p }),
      })
      self.postMessage({ type: 'ready' })
    } else if (data.type === 'transcribe') {
      const t0 = performance.now()
      // Without chunk_length_s Whisper's feature extractor silently TRUNCATES
      // input to the first 30 s — long dictations lost everything after the
      // first sentence. Chunk long clips; leave short ones on the fast path.
      // return_timestamps is REQUIRED with chunking: without it the chunk
      // merge aligns overlap by token matching and drops (or duplicates)
      // sentences at every 30s seam — measured 10/12 sentences surviving vs
      // 12/12 with the timestamp-based merge.
      const opts = data.audio.length > 30 * 16000
        ? { chunk_length_s: 30, stride_length_s: 5, return_timestamps: true }
        : {}
      const out = await asr(data.audio, opts)
      self.postMessage({
        type: 'result',
        text: (out.text || '').trim(),
        elapsedMs: performance.now() - t0,
      })
    }
  } catch (e) {
    self.postMessage({ type: 'error', message: String((e && e.message) || e) })
  }
}
