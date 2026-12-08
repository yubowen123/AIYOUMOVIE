'use strict'

const { createHash, createPublicKey, verify } = require('node:crypto')
const { createWriteStream } = require('node:fs')
const fs = require('node:fs/promises')
const path = require('node:path')
const { Readable, Transform } = require('node:stream')
const { pipeline } = require('node:stream/promises')

const updateBase = 'https://movie-activate.glimmervibe.cn/updates/v1/'
const manifestLimit = 64 * 1024
const installerLimit = 1024 * 1024 * 1024
const releaseVersion = /^(?:0|[1-9]\d{0,5})(?:\.(?:0|[1-9]\d{0,5})){2}$/
const updateError = code => Object.assign(new Error(code), { code })
const record = value => value !== null && typeof value === 'object' && !Array.isArray(value)

function decode(text) {
  if (typeof text !== 'string' || !/^[A-Za-z0-9_-]+$/.test(text)) throw updateError('UPDATE_INVALID')
  const data = Buffer.from(text, 'base64url')
  if (data.toString('base64url') !== text) throw updateError('UPDATE_INVALID')
  return data
}

async function pinnedKey(filename) {
  const info = await fs.stat(filename)
  if (!info.isFile() || info.size > 128) throw updateError('UPDATE_INVALID')
  const key = decode((await fs.readFile(filename, 'utf8')).trim())
  if (key.length !== 32) throw updateError('UPDATE_INVALID')
  const spki = Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), key])
  return createPublicKey({ key:spki, format:'der', type:'spki' })
}

async function readManifest(response, signingKeyPath) {
  if (!response.ok || !response.body) throw updateError('UPDATE_OFFLINE')
  let length = 0
  const chunks = []
  for await (const chunk of response.body) {
    length += chunk.byteLength
    if (length > manifestLimit) throw updateError('UPDATE_INVALID')
    chunks.push(chunk)
  }
  try {
    const envelope = JSON.parse(Buffer.concat(chunks, length).toString('utf8'))
    if (!record(envelope)) throw updateError('UPDATE_INVALID')
    const payload = decode(envelope.payload)
    const signature = decode(envelope.signature)
    const message = Buffer.from('AIYOUMOVIE app updates v1\n' + envelope.payload, 'utf8')
    if (signature.length !== 64 || !verify(null, message, await pinnedKey(signingKeyPath), signature)) {
      throw updateError('UPDATE_INVALID')
    }
    const release = JSON.parse(payload.toString('utf8'))
    if (!record(release) || release.schema !== 1 || typeof release.version !== 'string' ||
        !releaseVersion.test(release.version) || !record(release.platforms)) throw updateError('UPDATE_INVALID')
    const asset = release.platforms['windows-x64']
    const expected = 'AIYOUMOVIE-' + release.version + '-windows-x64-setup.exe'
    if (!record(asset) || asset.filename !== expected || typeof asset.sha256 !== 'string' ||
        !/^[a-f0-9]{64}$/i.test(asset.sha256) || !Number.isSafeInteger(asset.size) ||
        asset.size < 1 || asset.size > installerLimit) throw updateError('UPDATE_INVALID')
    return { version:release.version, filename:expected, size:asset.size, sha256:asset.sha256.toLowerCase() }
  } catch { throw updateError('UPDATE_INVALID') }
}

function newer(target, current) {
  const left = target.split('.').map(Number)
  const right = current.split('.').map(Number)
  const difference = left.findIndex((value, index) => value !== right[index])
  return difference >= 0 && left[difference] > right[difference]
}

async function download(fetchURL, release, file, signal, onProgress) {
  const response = await fetchURL(updateBase + release.filename, {
    redirect:'error', credentials:'omit', cache:'no-store', signal
  })
  if (!response.ok || !response.body) throw updateError('UPDATE_DOWNLOAD_FAILED')
  const hash = createHash('sha256')
  let received = 0
  let progress = 0
  const validate = new Transform({
    transform(chunk, encoding, callback) {
      received += chunk.length
      if (received > release.size) return callback(updateError('UPDATE_INVALID'))
      hash.update(chunk)
      const next = Math.min(99, Math.floor(received / release.size * 100))
      if (progress !== next) {
        progress = next
        onProgress?.(progress)
      }
      callback(null, chunk)
    }
  })
  await pipeline(Readable.fromWeb(response.body), validate, createWriteStream(file, { flags:'wx', mode:0o600 }), { signal })
  if (received !== release.size || hash.digest('hex') !== release.sha256) throw updateError('UPDATE_INVALID')
}

function createUpdater({ version, tempDirectory, signingKeyPath, fetchURL = fetch, openPath, onProgress }) {
  let offered
  let downloading

  async function check() {
    if (downloading) throw updateError('UPDATE_BUSY')
    if (!releaseVersion.test(version)) throw updateError('UPDATE_INVALID')
    offered = undefined
    let response
    try {
      response = await fetchURL(updateBase + 'app.json', {
        headers:{ Accept:'application/json' }, redirect:'error', credentials:'omit',
        cache:'no-store', signal:AbortSignal.timeout(10000)
      })
    } catch { throw updateError('UPDATE_OFFLINE') }
    const release = await readManifest(response, signingKeyPath)
    const available = newer(release.version, version)
    if (available) offered = release
    return { currentVersion:version, latestVersion:release.version, available }
  }

  async function install(expectedVersion) {
    if (downloading) throw updateError('UPDATE_BUSY')
    if (!offered || expectedVersion !== offered.version) throw updateError('UPDATE_MISSING')
    const release = offered
    const control = new AbortController()
    const signal = AbortSignal.any([control.signal, AbortSignal.timeout(15 * 60 * 1000)])
    downloading = control
    let folder
    let opened = false
    try {
      folder = await fs.mkdtemp(path.join(tempDirectory, 'AIYOUMOVIE-update-'))
      const file = path.join(folder, release.filename)
      onProgress?.(0)
      await download(fetchURL, release, file, signal, onProgress)
      signal.throwIfAborted()
      let error
      try { error = await openPath(file) }
      catch { throw updateError('UPDATE_OPEN_FAILED') }
      if (error) throw updateError('UPDATE_OPEN_FAILED')
      opened = true
      onProgress?.(100)
      return { version:release.version }
    } catch (error) {
      if (control.signal.aborted) throw updateError('UPDATE_CANCELED')
      if (typeof error.code === 'string' && error.code.startsWith('UPDATE_')) throw error
      throw updateError('UPDATE_DOWNLOAD_FAILED')
    } finally {
      if (!opened && folder) await fs.rm(folder, { recursive:true, force:true }).catch(() => {})
      downloading = undefined
    }
  }

  return { check, install, cancel() { offered = undefined; downloading?.abort() } }
}

module.exports = { createUpdater }
