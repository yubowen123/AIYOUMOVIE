'use strict'

const { createHash, createPublicKey, verify } = require('node:crypto')
const fs = require('node:fs/promises')
const path = require('node:path')

const base = 'https://movie-activate.glimmervibe.cn/updates/v1/'
const context = 'AIYOUMOVIE skills updates v1\n'
const manifestLimit = 160 * 1024
const fileLimit = 64 * 1024
const names = ['LICENSE', 'SKILL.md', 'UPSTREAM.md']
const receipt = '.aiyoumovie-managed.json'
const hash = bytes => createHash('sha256').update(bytes).digest('hex')

async function stat(file) {
  return fs.lstat(file).catch(error => {
    if (error.code === 'ENOENT') return undefined
    throw error
  })
}

async function directory(folder) {
  await fs.mkdir(folder, { recursive:true, mode:0o700 })
  if (!(await fs.lstat(folder)).isDirectory()) throw Error('The Skills directory is unavailable.')
}

async function readFile(file, limit) {
  const info = await stat(file)
  if (!info?.isFile() || info.size > limit) return undefined
  return fs.readFile(file)
}

function decode(value) {
  if (typeof value !== 'string' || !/^[\w-]+$/.test(value)) throw Error('Invalid Skills signature.')
  const bytes = Buffer.from(value, 'base64url')
  if (bytes.toString('base64url') !== value) throw Error('Invalid Skills signature.')
  return bytes
}

function validFiles(files) {
  return Array.isArray(files) && files.length === names.length && files.every((file, index) =>
    file?.name === names[index] && Number.isSafeInteger(file.size) && file.size > 0 &&
    file.size <= fileLimit && /^[a-f0-9]{64}$/.test(file.sha256))
}

async function catalog(bytes, keyPath) {
  const envelope = JSON.parse(bytes)
  const payload = decode(envelope?.payload)
  const signature = decode(envelope?.signature)
  const keyText = await readFile(keyPath, 128)
  const rawKey = decode(keyText?.toString('utf8').trim())
  if (rawKey.length !== 32 || signature.length !== 64) throw Error('Invalid Skills signature.')
  const spki = Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), rawKey])
  const key = createPublicKey({ key:spki, format:'der', type:'spki' })
  if (!verify(null, Buffer.from(context + envelope.payload), key, signature)) {
    throw Error('The cloud Skills signature could not be verified.')
  }
  const data = JSON.parse(payload)
  if (data?.schema !== 1 || !Number.isSafeInteger(data.release) || data.release < 1 ||
      !Array.isArray(data.skills) || data.skills.length < 1 || data.skills.length > 32 ||
      !data.skills.every(skill => /^aiyoumovie-default-[a-z0-9][a-z0-9-]{0,45}$/.test(skill?.id) && validFiles(skill.files)) ||
      new Set(data.skills.map(skill => skill.id)).size !== data.skills.length) throw Error('Invalid cloud Skills catalog.')
  return { ...data, payload:envelope.payload }
}

async function download(relativePath, maximum, fetchAsset, cancellation) {
  const timeout = AbortSignal.timeout(10_000)
  const signal = cancellation ? AbortSignal.any([cancellation, timeout]) : timeout
  const response = await fetchAsset(base + relativePath, { redirect:'error', signal })
  if (!response.ok || !response.body) throw Error('Cloud Skills download failed.')
  let size = 0
  const chunks = []
  for await (const chunk of response.body) {
    size += chunk.byteLength
    if (size > maximum) throw Error('Cloud Skills download exceeded its size limit.')
    chunks.push(chunk)
  }
  return Buffer.concat(chunks, size)
}

async function savedFiles(folder, files) {
  if (!(await stat(folder))?.isDirectory()) return false
  for (const file of files) {
    const data = await readFile(path.join(folder, file.name), file.size)
    if (!data || data.length !== file.size || hash(data) !== file.sha256) return false
  }
  return true
}

async function managed(folder) {
  const bytes = await readFile(path.join(folder, receipt), 8192)
  try {
    const entries = (await fs.readdir(folder)).sort()
    const { schema, files } = JSON.parse(bytes)
    return schema === 1 && validFiles(files) && entries.join(',') === [receipt, ...names].join(',') &&
      await savedFiles(folder, files)
  } catch { return false }
}

function versionFolder(cache, release) {
  return path.join(cache, String(release))
}

async function installSkill(cache, manifest, home, skill, ownsLegacy) {
  const source = path.join(versionFolder(cache, manifest.release), skill.id)
  if (!(await savedFiles(source, skill.files))) throw Error('A cached cloud Skill failed verification.')
  const root = path.join(home, 'skills')
  const target = path.join(root, skill.id)
  await directory(home)
  await directory(root)
  const canReplace = folder => managed(folder).then(owned => owned || ownsLegacy(folder, skill.id))
  const old = await stat(target)
  if (old && (!old.isDirectory() || !(await canReplace(target)))) return 'present'
  if (old && await savedFiles(target, skill.files)) return 'present'

  const stage = await fs.mkdtemp(path.join(root, '.cloud-skill-'))
  const incoming = path.join(stage, 'incoming')
  const previous = path.join(stage, 'previous')
  let moved = false
  let keepPrevious = false
  try {
    await directory(incoming)
    for (const name of names) await fs.copyFile(path.join(source, name), path.join(incoming, name))
    if (!(await savedFiles(incoming, skill.files))) throw Error('A staged Skill failed verification.')
    await fs.writeFile(path.join(incoming, receipt), JSON.stringify({ schema:1, files:skill.files }), { mode:0o600 })
    if (old) {
      await fs.rename(target, previous)
      moved = true
      if (!(await canReplace(previous))) throw Error('A Skill changed during the update.')
    } else if (await stat(target)) return 'present'
    await fs.rename(incoming, target)
    moved = false
    return 'installed'
  } finally {
    if (moved) {
      try { await fs.rename(previous, target) }
      catch { keepPrevious = true }
    }
    if (!keepPrevious) await fs.rm(stage, { recursive:true, force:true })
  }
}

async function materialize(cache, manifest, homes, ownsLegacy, signal) {
  const result = { installed:0, present:0, unavailable:0, skillsRelease:manifest.release }
  for (const home of new Set(homes)) {
    signal?.throwIfAborted()
    const outcomes = await Promise.allSettled(manifest.skills.map(skill => installSkill(cache, manifest, home, skill, ownsLegacy)))
    for (const item of outcomes) result[item.status === 'fulfilled' ? item.value : 'unavailable']++
  }
  signal?.throwIfAborted()
  return result
}

async function installCachedCloudSkills(cacheRoot, home, keyPath, ownsLegacy) {
  const cache = path.join(cacheRoot, 'CloudSkills')
  const manifest = await latestCatalog(cache, keyPath)
  return manifest ? materialize(cache, manifest, [home], ownsLegacy) : undefined
}

async function latestCatalog(cache, keyPath) {
  if (!(await stat(cache))?.isDirectory()) return undefined
  const entries = await fs.readdir(cache, { withFileTypes:true })
  const versions = entries.filter(item => item.isDirectory() && /^[1-9]\d*$/.test(item.name))
    .map(item => Number(item.name)).filter(Number.isSafeInteger).sort((a,b) => b-a)
  for (const release of versions) {
    try {
      const bytes = await readFile(path.join(versionFolder(cache, release), 'manifest.json'), manifestLimit)
      const found = bytes && await catalog(bytes, keyPath)
      if (found?.release === release) return found
    } catch {
      // A damaged local catalog should not prevent an earlier verified release from opening.
    }
  }
}

async function hasRelease(folder, manifest, encoded) {
  const stored = await readFile(path.join(folder, 'manifest.json'), manifestLimit)
  if (!stored?.equals(encoded)) return false
  for (const skill of manifest.skills) {
    if (!(await savedFiles(path.join(folder, skill.id), skill.files))) return false
  }
  return true
}

async function fetchRelease(stage, manifest, fetchAsset, signal) {
  const downloads = await Promise.allSettled(manifest.skills.map(async skill => {
    const destination = path.join(stage, skill.id)
    await directory(destination)
    for (const file of skill.files) {
      const relative = 'skills/' + manifest.release + '/' + skill.id + '/' + file.name
      const content = await download(relative, file.size, fetchAsset, signal)
      if (content.length !== file.size || hash(content) !== file.sha256) throw Error('Cloud Skill integrity check failed.')
      await fs.writeFile(path.join(destination, file.name), content, { mode:0o600 })
    }
  }))
  const failed = downloads.find(result => result.status === 'rejected')
  if (failed) throw failed.reason
}

async function updateCloudSkills(cacheRoot, homes, keyPath, ownsLegacy, fetchAsset = globalThis.fetch, signal) {
  signal?.throwIfAborted()
  const cache = path.join(cacheRoot, 'CloudSkills')
  await directory(cacheRoot)
  await directory(cache)
  const bytes = await download('skills.json', manifestLimit, fetchAsset, signal)
  const manifest = await catalog(bytes, keyPath)
  const previous = await latestCatalog(cache, keyPath)
  if (previous && (previous.release > manifest.release || (previous.release === manifest.release && previous.payload !== manifest.payload))) {
    throw Error('The cloud Skills catalog is older or has a conflicting release.')
  }
  const folder = versionFolder(cache, manifest.release)
  if (previous?.release !== manifest.release || !(await hasRelease(folder, manifest, bytes))) {
    const stage = await fs.mkdtemp(path.join(cache, '.download-'))
    const incoming = path.join(stage, 'release')
    try {
      await directory(incoming)
      await fetchRelease(incoming, manifest, fetchAsset, signal)
      await fs.writeFile(path.join(incoming, 'manifest.json'), bytes, { mode:0o600 })
      signal?.throwIfAborted()
      if ((await stat(folder)) && !(await hasRelease(folder, manifest, bytes))) {
        await fs.rename(folder, path.join(stage, 'damaged'))
      }
      try { await fs.rename(incoming, folder) }
      catch (error) { if (!(await hasRelease(folder, manifest, bytes))) throw error }
    } finally {
      await fs.rm(stage, { recursive:true, force:true })
    }
  }
  const current = await latestCatalog(cache, keyPath)
  if (!current || current.release < manifest.release) throw Error('The cloud Skills release could not be saved.')
  return materialize(cache, current, homes, ownsLegacy, signal)
}

module.exports = { installCachedCloudSkills, updateCloudSkills }
