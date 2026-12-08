'use strict'

const { spawn } = require('node:child_process')
const { createHash } = require('node:crypto')
const { createReadStream, createWriteStream } = require('node:fs')
const fs = require('node:fs/promises')
const path = require('node:path')
const readline = require('node:readline')
const { Readable, Transform } = require('node:stream')
const { pipeline } = require('node:stream/promises')
const { promisify } = require('node:util')

const nodeArchive = 'node-v26.13.1-win-x64'
const nodeDownload = {
  url: 'https://nodejs.org/dist/v26.13.1/' + nodeArchive + '.zip',
  sha256: 'e2edda75bfb089654705cf65a13b58933bfd5f57148e8ebda916f58a2474f1f7',
  size: 41166246
}
const dshVersion = '0.2.3-alpha.3'
const installedDSH = 'AIYOUMOVIE-RUNTIME.txt'
const registry = 'https://registry.npmjs.org/'
const speechModel = 'ggml-base-q5_1.bin'
const modelDownload = {
  url: 'https://huggingface.co/ggerganov/whisper.cpp/resolve/f281eb45af861ab5e5297d23694b7d46e090c02c/' + speechModel,
  sha256: '422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898',
  size: 59707625
}

function componentError(code) {
  return Object.assign(new Error('Component installation failed.'), { code })
}

async function download(fetchURL, release, destination, signal, progress) {
  const downloadSignal = AbortSignal.any([signal, AbortSignal.timeout(15 * 60 * 1000)])
  let response
  try {
    response = await fetchURL(release.url, { credentials:'omit', signal:downloadSignal })
  } catch {
    signal.throwIfAborted()
    throw componentError('network')
  }
  if (!response.ok || !response.body) throw componentError('network')

  const digest = createHash('sha256')
  let received = 0
  const verify = new Transform({
    transform(chunk, _encoding, done) {
      received += chunk.length
      if (received > release.size) return done(componentError('integrity'))
      digest.update(chunk)
      progress(received / release.size)
      done(null, chunk)
    }
  })
  try {
    await pipeline(Readable.fromWeb(response.body), verify, createWriteStream(destination, { flag:'wx' }),
      { signal:downloadSignal })
  } catch (error) {
    signal.throwIfAborted()
    if (['EACCES', 'EPERM', 'ENOSPC', 'integrity'].includes(error.code)) throw error
    throw componentError('network')
  }
  if (received !== release.size || digest.digest('hex') !== release.sha256) throw componentError('integrity')
}

function execute(program, args, { cwd, env, signal, onLine }) {
  signal.throwIfAborted()
  return new Promise((resolve, reject) => {
    const child = spawn(program, args, { cwd, env, windowsHide:true,
      stdio:['ignore', onLine ? 'pipe' : 'ignore', 'ignore'] })
    if (onLine) readline.createInterface({ input: child.stdout }).on('line', onLine)
    const abort = () => {
      if (!child.pid || child.exitCode !== null || child.signalCode !== null) return
      const system = process.env.SystemRoot || 'C:\\Windows'
      const killer = spawn(path.join(system, 'System32', 'taskkill.exe'), ['/pid', String(child.pid), '/t', '/f'],
        { windowsHide:true, stdio:'ignore' })
      killer.on('error', () => child.kill())
      killer.on('exit', status => { if (status !== 0 && child.exitCode === null) child.kill() })
    }
    signal.addEventListener('abort', abort, { once:true })
    if (signal.aborted) abort()
    let failure
    child.on('error', error => { failure = error })
    child.on('close', status => {
      signal.removeEventListener('abort', abort)
      if (signal.aborted) reject(signal.reason)
      else if (failure) reject(failure)
      else if (status === 0) resolve()
      else reject(componentError('install'))
    })
  })
}

function installerEnvironment(stage) {
  const system = new Set(['PATH', 'SYSTEMROOT', 'WINDIR', 'SYSTEMDRIVE', 'COMSPEC',
    'PROGRAMFILES', 'PROGRAMFILES(X86)', 'PROGRAMDATA', 'PATHEXT', 'OS', 'PROCESSOR_ARCHITECTURE',
    'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY'])
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => system.has(key.toUpperCase())))
  return { ...env, HOME:stage, USERPROFILE:stage, APPDATA:stage, LOCALAPPDATA:stage, TEMP:stage, TMP:stage }
}

function proxyURL(resolution) {
  const schemes = { PROXY:'http', HTTP:'http', HTTPS:'https', SOCKS:'socks4', SOCKS4:'socks4', SOCKS5:'socks5' }
  for (const entry of resolution.split(';')) {
    const [type, address] = entry.trim().split(/\s+/)
    if (type === 'DIRECT') return undefined
    const scheme = schemes[type]
    if (!scheme || !/^(?:\[[a-f0-9:]+\]|[\w.\-]+):\d{1,5}$/i.test(address || '')) continue
    try {
      const url = new URL(scheme + '://' + address)
      if (url.hostname && Number(address.slice(address.lastIndexOf(':') + 1)) > 0) return url.href
    } catch { /* Try the next supported system proxy. */ }
  }
}

async function extractNode(archive, output, signal) {
  const { open } = require('yauzl')
  const zip = await promisify(open)(archive, { lazyEntries:true, strictFileNames:true, autoClose:false })
  const streamForEntry = promisify(zip.openReadStream.bind(zip))
  const prefix = nodeArchive + '/'
  async function writeEntry(entry) {
    signal.throwIfAborted()
    if (!entry.fileName.startsWith(prefix) || entry.fileName.endsWith('/')) return
    const name = entry.fileName.slice(prefix.length)
    if (name !== 'node.exe' && name !== 'LICENSE' && !name.startsWith('node_modules/npm/')) return
    const destination = path.join(output, name)
    await fs.mkdir(path.dirname(destination), { recursive:true })
    await pipeline(await streamForEntry(entry), createWriteStream(destination, { flag:'wx' }), { signal })
  }
  try {
    await new Promise((resolve, reject) => {
      zip.on('error', reject)
      zip.on('end', resolve)
      zip.on('entry', entry => { void writeEntry(entry).then(() => zip.readEntry(), reject) })
      zip.readEntry()
    })
  } finally {
    zip.close()
  }
}

function hasFile(filename, size) {
  return fs.lstat(filename).then(info => info.isFile() && (size === undefined ? info.size > 0 : info.size === size), () => false)
}

async function verifyDSHRuntime(runtime, setup, signal) {
  const node = path.join(runtime, 'bin', process.platform === 'win32' ? 'node.exe' : 'node')
  await execute(node, [path.join(setup, 'install-dsh.cjs'), '--check', runtime], {
    cwd:runtime, env:installerEnvironment(runtime),
    signal:AbortSignal.any([signal, AbortSignal.timeout(20000)])
  })
}

function getModelResult(job, signal, onProgress) {
  signal.throwIfAborted()
  return new Promise((resolve, reject) => {
    const cleanup = () => {
      signal.removeEventListener('abort', abort)
      job.listeners.delete(onProgress)
    }
    const abort = () => {
      cleanup()
      if (!job.listeners.size && !job.finished) job.controller.abort()
      reject(signal.reason)
    }
    signal.addEventListener('abort', abort, { once:true })
    job.listeners.add(onProgress)
    if (job.progress !== undefined) onProgress(job.progress)
    job.work.then(resolve, reject).finally(cleanup).catch(() => {})
  })
}

function createComponents({ directory, agentSetup, devDSH, devModel, fetchURL = fetch, resolveProxy, onDSHProgress }) {
  const dshDirectory = devDSH || path.join(directory, 'DSH-' + dshVersion + '-r1')
  const dshCache = path.join(directory, '.dsh-cache')
  const modelDirectory = path.join(directory, 'Speech')
  const modelFile = path.join(modelDirectory, speechModel)
  let dshJob
  let modelJob
  let checkedModel

  async function dshReady() {
    if (devDSH) return true
    const required = ['bin/node.exe', 'node_modules/.package-lock.json', 'node_modules/@deepseek-ai/dsh/lib/bin.js',
      'node_modules/openai/package.json', 'node_modules/@anthropic-ai/sdk/package.json']
    if (!(await Promise.all(required.map(name => hasFile(path.join(dshDirectory, name))))).every(Boolean)) return false
    const version = await fs.readFile(path.join(dshDirectory, installedDSH), 'utf8').catch(() => null)
    return version === dshVersion
  }

  async function dshState() {
    return dshJob?.state || { phase:await dshReady() ? 'ready' : 'missing' }
  }

  async function downloadDSH(job) {
    const signal = job.controller.signal
    await fs.mkdir(directory, { recursive:true })
    const stage = await fs.mkdtemp(path.join(directory, '.dsh-'))
    const ready = path.join(stage, 'runtime')
    const unpacked = path.join(stage, 'node')
    const archive = path.join(dshCache, nodeArchive + '.zip')
    const report = state => { job.state = state; onDSHProgress(state) }
    let preserveStage = false
    try {
      await fs.mkdir(dshCache, { recursive:true })
      let verified = false
      if (await hasFile(archive, nodeDownload.size)) {
        const digest = createHash('sha256')
        for await (const chunk of createReadStream(archive, { signal })) digest.update(chunk)
        verified = digest.digest('hex') === nodeDownload.sha256
      }
      if (!verified) {
        const partial = path.join(stage, nodeArchive + '.zip')
        await download(fetchURL, nodeDownload, partial, signal, progress => {
          if (Math.floor(progress * 100) !== Math.floor(job.state.progress * 100)) report({ phase:'download', progress })
        })
        await fs.rename(partial, archive)
      }
      report({ phase:'install' })
      const env = installerEnvironment(stage)
      if (!Object.keys(env).some(key => /^https_proxy$/i.test(key))) {
        const proxy = proxyURL(await resolveProxy?.(registry).catch(() => '') || '')
        if (proxy) env.HTTPS_PROXY = proxy
      }
      await fs.mkdir(unpacked)
      await extractNode(archive, unpacked, signal)
      const node = path.join(ready, 'bin', 'node.exe')
      await fs.mkdir(path.dirname(node), { recursive:true })
      await fs.copyFile(path.join(unpacked, 'node.exe'), node)
      await fs.copyFile(path.join(unpacked, 'LICENSE'), path.join(ready, 'Node-LICENSE'))
      await execute(node, [path.join(agentSetup, 'install-dsh.cjs'),
        path.join(unpacked, 'node_modules', 'npm', 'bin', 'npm-cli.js'), ready, path.join(dshCache, 'npm')],
        { cwd:stage, env, signal, onLine:line => { if (line === 'verify') report({ phase:'verify' }) } })
      signal.throwIfAborted()
      await fs.writeFile(path.join(ready, installedDSH), dshVersion, { flag:'wx' })
      // A version-specific directory exists only after a successful verified install. Keep a
      // damaged prior directory available for recovery if replacing it fails.
      const prior = path.join(stage, 'prior')
      let backedUp = false
      try { await fs.rename(dshDirectory, prior); backedUp = true }
      catch (error) { if (error.code !== 'ENOENT') throw error }
      try { await fs.rename(ready, dshDirectory) }
      catch (error) {
        if (backedUp) {
          try { await fs.rename(prior, dshDirectory) }
          catch { preserveStage = true }
        }
        throw error
      }
    } finally {
      if (!preserveStage) await fs.rm(stage, { recursive:true, force:true, maxRetries:4, retryDelay:120 }).catch(() => {})
    }
  }

  async function installDSH({ repair = false } = {}) {
    if (devDSH || (!repair && await dshReady())) return
    if (dshJob) return dshJob.work
    const state = { phase:'download', progress:0 }
    const job = { controller:new AbortController(), state }
    dshJob = job
    onDSHProgress(state)
    job.work = downloadDSH(job).finally(() => { dshJob = undefined })
    return job.work
  }

  function cancelDSH() {
    dshJob?.controller.abort()
  }

  async function modelFingerprint() {
    const stat = await fs.lstat(modelFile).catch(() => null)
    return stat?.isFile() && stat.size === modelDownload.size ? [stat.ino, stat.mtimeMs, stat.ctimeMs].join(':') : undefined
  }

  async function prepareModel(job) {
    const signal = job.controller.signal
    const prior = await modelFingerprint()
    signal.throwIfAborted()
    if (prior === checkedModel && prior !== undefined) return modelFile
    if (prior !== undefined) {
      const digest = createHash('sha256')
      for await (const chunk of createReadStream(modelFile, { signal })) digest.update(chunk)
      if (digest.digest('hex') === modelDownload.sha256 && prior === await modelFingerprint()) {
        checkedModel = prior
        return modelFile
      }
    }
    job.progress = 0
    for (const notify of job.listeners) notify(0)
    await fs.mkdir(modelDirectory, { recursive:true })
    const stage = await fs.mkdtemp(path.join(modelDirectory, '.model-'))
    try {
      const partial = path.join(stage, speechModel)
      await download(fetchURL, modelDownload, partial, signal, progress => {
        if (Math.floor(progress * 100) === Math.floor(job.progress * 100)) return
        job.progress = progress
        for (const notify of job.listeners) notify(progress)
      })
      signal.throwIfAborted()
      await fs.rename(partial, modelFile)
      checkedModel = await modelFingerprint()
      return modelFile
    } finally {
      await fs.rm(stage, { recursive:true, force:true, maxRetries:4, retryDelay:120 }).catch(() => {})
    }
  }

  async function getModel({ signal, onProgress = () => {} }) {
    signal.throwIfAborted()
    if (devModel && await hasFile(devModel)) return devModel
    signal.throwIfAborted()
    if (!modelJob || modelJob.controller.signal.aborted) {
      const job = { controller:new AbortController(), listeners:new Set() }
      modelJob = job
      job.work = prepareModel(job).finally(() => {
        job.finished = true
        if (modelJob === job) modelJob = undefined
      })
    }
    return getModelResult(modelJob, signal, onProgress)
  }

  function stop() {
    const jobs = [dshJob, modelJob].filter(Boolean)
    for (const job of jobs) job.controller.abort()
    return Promise.allSettled(jobs.map(job => job.work))
  }

  return { dshDirectory, dshReady, dshState, installDSH, cancelDSH, getModel, stop, get installing() { return Boolean(dshJob || modelJob) } }
}

module.exports = { createComponents, speechModel, verifyDSHRuntime }
