'use strict';

const { spawn } = require('node:child_process');
const { createHash, randomUUID } = require('node:crypto');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');

const rate = 16_000;
const cacheVersion = 3;
const modelName = 'ggml-base-q5_1.bin';
const sampleBytes = 64 * 1024;

async function identity(filename, sample = false, stableVerifiedModel = false) {
  const file = await fs.open(filename, 'r');
  try {
    const stat = await file.stat({ bigint: true });
    if (!stat.isFile() || !stat.size) throw new Error('Speech requires a readable file.');
    // The pinned release model is verified by the component loader. Creating a temporary hard
    // link for Whisper must not invalidate its transcript cache on filesystems that update ctime.
    const signature = [stat.dev, stat.ino, stat.size, stat.mtimeNs,
      ...(stableVerifiedModel ? [] : [stat.ctimeNs])].join(':');
    if (!sample) return signature;

    const size = Number(stat.size);
    if (!Number.isSafeInteger(size)) throw new Error('The speech source is too large.');
    const offsets = new Set([0, Math.max(0, Math.floor((size - sampleBytes) / 2)), Math.max(0, size - sampleBytes)]);
    const digest = createHash('sha256');
    for (const position of offsets) {
      const bytes = Buffer.allocUnsafe(Math.min(size, sampleBytes));
      const { bytesRead } = await file.read(bytes, 0, bytes.length, position);
      digest.update(bytes.subarray(0, bytesRead));
    }
    return signature + ':' + digest.digest('hex');
  } finally {
    await file.close();
  }
}

function abortError() {
  return new DOMException('Speech transcription was cancelled.', 'AbortError');
}

function checkCancelled(signal) {
  if (signal?.aborted) throw abortError();
}

function normalizeLanguage(value) {
  if (typeof value !== 'string') throw new Error('Choose a valid speech language.');
  const name = value.trim().toLowerCase();
  if (name === 'auto') return name;
  if (!/^[a-z]{2,3}(?:[-_][a-z0-9]{2,8})*$/.test(name)) throw new Error('Choose a valid speech language.');
  return name.split(/[-_]/)[0];
}

function mediaDuration(asset) {
  return Number.isFinite(asset.duration) && asset.duration > 0 ? asset.duration : 0;
}

function processAudio(program, args, { cwd, signal, progress, label }) {
  checkCancelled(signal);
  return new Promise((resolve, reject) => {
    const child = spawn(program, args, {
      cwd, signal, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe']
    });
    let failure;
    let diagnostics = '';
    for (const stream of [child.stdout, child.stderr]) {
      stream.setEncoding('utf8');
      let incomplete = '';
      stream.on('error', error => { failure ??= error; });
      stream.on('data', chunk => {
        diagnostics = (diagnostics + chunk).slice(-1800);
        const lines = (incomplete + chunk).split(/[\r\n]/);
        incomplete = lines.pop().slice(-1800);
        for (const line of lines) progress(line);
      });
      stream.on('end', () => progress(incomplete));
    }
    child.on('error', error => { failure = error; });
    child.on('close', (code, exitSignal) => {
      if (signal?.aborted) return reject(abortError());
      if (failure) return reject(new Error(label + ' could not start: ' + failure.message));
      if (code !== 0) {
        const explanation = diagnostics.trim();
        return reject(new Error(label + ' failed (' + (code ?? exitSignal) + ')' + (explanation ? ': ' + explanation : '.')));
      }
      resolve();
    });
  });
}

// Read the generated 16-bit PCM file without holding the decoded audio in memory. Empty input and
// digital silence otherwise sometimes give Whisper a plausible-looking subtitle.
async function pcmInfo(filename, signal) {
  const file = await fs.open(filename, 'r');
  try {
    const { size } = await file.stat();
    const header = Buffer.alloc(12);
    const chunk = Buffer.alloc(8);
    await file.read(header, 0, header.length, 0);
    if (header.toString('ascii', 0, 4) !== 'RIFF' || header.toString('ascii', 8) !== 'WAVE') {
      throw new Error('FFmpeg did not produce PCM audio.');
    }
    let at = header.length;
    while (at + chunk.length <= size) {
      const result = await file.read(chunk, 0, chunk.length, at);
      if (result.bytesRead !== chunk.length) break;
      const length = chunk.readUInt32LE(4);
      const content = at + chunk.length;
      if (chunk.toString('ascii', 0, 4) === 'data') {
        const bytes = Math.max(0, Math.min(length, size - content));
        const samples = Buffer.alloc(64 * 1024);
        for (let read = 0; read + 1 < bytes; ) {
          checkCancelled(signal);
          const { bytesRead } = await file.read(samples, 0, Math.min(samples.length, bytes - read), content + read);
          if (bytesRead < 2) break;
          for (let position = 0; position + 1 < bytesRead; position += 2) {
            if (Math.abs(samples.readInt16LE(position)) > 4) {
              const onset = (read + position) / (rate * 2);
              // Give the recognizer a short lead-in and retain absolute source offsets.
              const offset = onset > 0.2 ? Math.floor((onset - 0.04) * 1000) : 0;
              return { duration: bytes / (rate * 2), silent: false, offset };
            }
          }
          read += bytesRead - bytesRead % 2;
        }
        return { duration: bytes / (rate * 2), silent: true };
      }
      at = content + length + length % 2;
    }
    throw new Error('The extracted audio has no PCM data chunk.');
  } finally {
    await file.close();
  }
}

function range(record, floor, ceiling) {
  const offsets = record?.offsets;
  if (!Number.isFinite(offsets?.from) || !Number.isFinite(offsets?.to)) return null;
  const start = Math.max(floor, offsets.from / 1000);
  const end = Math.min(ceiling, offsets.to / 1000);
  return end > start ? { start, end } : null;
}

function timedWords(tokens, segment) {
  const words = [];
  let pending;
  for (const token of Array.isArray(tokens) ? tokens : []) {
    if (typeof token?.text !== 'string' || token.text.includes('\ufffd') || /^\[[_A-Z].*\]$/.test(token.text)) continue;
    const text = token.text.trim();
    if (!text) continue;
    const times = range(token, segment.start, segment.end);
    const writtenTogether = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Thai}]/u.test(text);
    if (pending && !/^\s/u.test(token.text) && !writtenTogether) {
      pending.text += text;
      if (times) pending.end = Math.max(pending.end, times.end);
    } else {
      pending = times && { ...times, text };
      if (pending) words.push(pending);
    }
  }
  return words;
}

function transcript(document, duration, audioDuration, language) {
  if (!Array.isArray(document?.transcription)) throw new Error('Whisper returned an invalid transcription file.');
  const segments = [];
  const words = [];
  for (const entry of document.transcription) {
    const times = range(entry, 0, audioDuration);
    const text = typeof entry?.text === 'string' ? entry.text.trim() : '';
    if (!times || !text) continue;
    const segment = { ...times, text };
    segments.push(segment);
    words.push(...timedWords(entry.tokens, segment));
  }
  return { language: document.result?.language || language, duration, segments, words };
}

async function ensureModelForCli(model, cwd) {
  if (process.platform !== 'win32') return model;
  // The Windows CLI opens narrow strings. A relative ASCII name works under Unicode user folders
  // even when the actual runtime and cache directories cannot be expressed in the system code page.
  const local = path.join(cwd, 'model.bin');
  try {
    await fs.link(model, local);
  } catch (error) {
    if (!['EXDEV', 'EPERM', 'EACCES', 'ENOSYS', 'ENOTSUP'].includes(error.code)) throw error;
    await fs.copyFile(model, local);
  }
  return 'model.bin';
}

function publishProgress(callback, value) {
  try { callback?.(value); } catch { /* A progress observer cannot affect an inference job. */ }
}

function responseFor(record, words) {
  return structuredClone(words ? record : { language: record.language, duration: record.duration, segments: record.segments });
}

async function readCached(filename) {
  const saved = await fs.readFile(filename, 'utf8').then(JSON.parse).catch(() => null);
  return saved?.version === cacheVersion && Number.isFinite(saved.data?.duration) &&
    Array.isArray(saved.data?.segments) && Array.isArray(saved.data?.words) ? saved.data : null;
}

async function saveCache(filename, data) {
  const temporary = filename + '.' + randomUUID() + '.tmp';
  try {
    await fs.writeFile(temporary, JSON.stringify({ version: cacheVersion, data }), { flag: 'wx' });
    await fs.rename(temporary, filename);
  } finally {
    await fs.unlink(temporary).catch(() => {});
  }
}

function createTranscriber({ ffmpeg, runtimeDirectory, workDirectory, getModel, verifiedModel = false }) {
  const engine = process.platform === 'win32' ? path.join(runtimeDirectory, 'whisper-cli.exe')
    : process.env.AIYOUMOVIE_DEV_WHISPER || path.join(runtimeDirectory, 'whisper-cli');
  const defaultModel = process.platform === 'win32' ? path.join(runtimeDirectory, modelName)
    : process.env.AIYOUMOVIE_DEV_WHISPER_MODEL || path.join(runtimeDirectory, modelName);
  const cache = path.resolve(workDirectory, 'speech');
  const jobs = new Map();
  const cores = os.availableParallelism();
  const capacity = cores >= 8 ? 2 : 1;
  const threads = Math.max(1, Math.min(4, Math.floor(cores / capacity)));
  let occupied = 0;
  const waiting = [];

  async function takeSlot(signal) {
    if (occupied < capacity) {
      checkCancelled(signal);
      occupied++;
      return;
    }
    await new Promise((resolve, reject) => {
      const grant = () => {
        signal.removeEventListener('abort', cancel);
        resolve();
      };
      const cancel = () => {
        const index = waiting.indexOf(grant);
        if (index >= 0) waiting.splice(index, 1);
        reject(abortError());
      };
      checkCancelled(signal);
      waiting.push(grant);
      signal.addEventListener('abort', cancel, { once: true });
    });
  }

  function releaseSlot() {
    const next = waiting.shift();
    if (next) next();
    else occupied--;
  }

  async function recognize(source, duration, language, model, signal, report) {
    await takeSlot(signal);
    let cwd;
    try {
      checkCancelled(signal);
      cwd = await fs.mkdtemp(path.join(cache, 'speech-'));
      report(0.02);
      await processAudio(ffmpeg, [
        '-hide_banner', '-nostdin', '-loglevel', 'error', '-y', '-progress', 'pipe:1',
        '-copyts', '-start_at_zero', '-protocol_whitelist', 'file', '-i', source, '-map', '0:a:0',
        '-vn', '-sn', '-dn', '-af', 'aresample=16000:async=1:first_pts=0', '-ac', '1',
        '-ar', String(rate), '-c:a', 'pcm_s16le', 'speech.wav'
      ], {
        cwd, signal, label: 'Audio extraction',
        progress: line => {
          const time = /^out_time_us=(\d+)$/.exec(line);
          if (time && duration) report(Math.min(0.11, 0.02 + 0.09 * Number(time[1]) / (duration * 1e6)));
        }
      });
      const audio = await pcmInfo(path.join(cwd, 'speech.wav'), signal);
      const sourceDuration = duration || audio.duration;
      if (audio.silent) return { language, duration: sourceDuration, segments: [], words: [] };

      const nativeModel = await ensureModelForCli(model, cwd);
      checkCancelled(signal);
      report(0.13);
      await processAudio(engine, [
        '--model', nativeModel, '--file', 'speech.wav', '--language', language, '--threads', String(threads),
        '--no-gpu', '--print-progress', '--offset-t', String(audio.offset), '--max-len', '48', '--split-on-word',
        '--temperature-inc', '0',
        '--output-json-full', '--output-file', 'transcription'
      ], {
        cwd, signal, label: 'Speech recognition',
        progress: line => {
          const percent = /progress\s*=\s*(\d+)%/i.exec(line);
          if (percent) report(Math.min(0.98, 0.13 + 0.85 * Number(percent[1]) / 100));
        }
      });
      checkCancelled(signal);
      const document = JSON.parse(await fs.readFile(path.join(cwd, 'transcription.json'), 'utf8'));
      return transcript(document, sourceDuration, Math.min(sourceDuration, audio.duration), language);
    } finally {
      try {
        if (cwd) await fs.rm(cwd, { recursive: true, force: true, maxRetries: 4, retryDelay: 80 });
      } finally {
        releaseSlot();
      }
    }
  }

  function subscribe(job, { signal, words, onProgress }) {
    return new Promise((resolve, reject) => {
      const detach = () => {
        signal?.removeEventListener('abort', cancel);
        job.listeners.delete(listener);
      };
      const cancel = () => {
        detach();
        if (!job.listeners.size && !job.finished) job.controller.abort();
        reject(abortError());
      };
      const listener = value => publishProgress(onProgress, value);
      if (signal?.aborted) return cancel();
      job.listeners.add(listener);
      signal?.addEventListener('abort', cancel, { once: true });
      listener(job.progress);
      job.work.then(record => {
        detach();
        resolve(responseFor(record, words));
      }, error => {
        detach();
        reject(error);
      });
    });
  }

  return async function transcribe(asset, { language = 'auto', words = false, signal, onProgress, onModelProgress } = {}) {
    checkCancelled(signal);
    const selection = normalizeLanguage(language);
    if (!asset || typeof asset.path !== 'string' || !path.isAbsolute(asset.path)) {
      throw new Error('Select an imported audio or video file to transcribe.');
    }
    if (asset.kind !== 'audio' && !asset.hasAudio) throw new Error('This media has no audio track.');
    const source = await fs.realpath(asset.path);
    const model = getModel ? await getModel({ signal, onProgress:onModelProgress }) : defaultModel;
    const [sourceKey, modelKey, engineKey] = await Promise.all([
      identity(source, true), identity(model, false, verifiedModel).catch(() => { throw new Error('The multilingual speech model is missing.'); }),
      identity(engine).catch(() => { throw new Error('The bundled offline speech engine is missing.'); })
    ]);
    checkCancelled(signal);
    const duration = mediaDuration(asset);
    const key = createHash('sha256').update(JSON.stringify([
      cacheVersion, sourceKey, modelKey, engineKey, selection, duration
    ])).digest('hex');
    await fs.mkdir(cache, { recursive: true });
    const filename = path.join(cache, key + '.json');
    const cached = await readCached(filename);
    checkCancelled(signal);
    if (cached) {
      publishProgress(onProgress, 1);
      return responseFor(cached, words);
    }

    let job = jobs.get(key);
    if (!job || job.controller.signal.aborted) {
      const active = { controller: new AbortController(), listeners: new Set(), progress: 0, finished: false };
      const report = value => {
        if (value <= active.progress) return;
        active.progress = value;
        for (const listener of active.listeners) listener(value);
      };
      const jobSignal = active.controller.signal;
      jobs.set(key, active);
      active.work = (async () => {
        const record = await recognize(source, duration, selection, model, jobSignal, report);
        if (await identity(source, true) !== sourceKey) {
          throw new Error('The source media changed during transcription. Retry with the updated file.');
        }
        checkCancelled(jobSignal);
        await saveCache(filename, record);
        report(1);
        return record;
      })().finally(() => {
        active.finished = true;
        if (jobs.get(key) === active) jobs.delete(key);
      });
      job = active;
    }
    return subscribe(job, { signal, words, onProgress });
  };
}

module.exports = { createTranscriber };
