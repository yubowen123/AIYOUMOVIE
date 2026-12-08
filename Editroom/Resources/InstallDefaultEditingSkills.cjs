'use strict'

const { createHash } = require('node:crypto')
const fs = require('node:fs/promises')
const path = require('node:path')
const { createInterface } = require('node:readline')
const catalog = require('./DefaultEditingSkills.json')
const { installCachedCloudSkills, updateCloudSkills } = require('./MovieCloudSkills.cjs')

const assetLimit = 64 * 1024
const raw = `https://raw.githubusercontent.com/${catalog.repository}/${catalog.revision}/`
const source = `https://github.com/${catalog.repository}/blob/${catalog.revision}/`
const digest = bytes => createHash('sha256').update(bytes).digest('hex')
const stat = file => fs.lstat(file).catch(error => {
  if (error.code === 'ENOENT') return undefined
  throw error
})

async function directory(folder) {
  await fs.mkdir(folder, { recursive: true, mode: 0o700 })
  if (!(await fs.lstat(folder)).isDirectory()) throw Error('Default Skill path is not a directory.')
}

async function verifiedFile(file, expected) {
  const info = await stat(file)
  if (!info?.isFile() || info.size > assetLimit) return undefined
  const data = await fs.readFile(file)
  return digest(data) === expected ? data : undefined
}

async function asset(cache, name, expected, fetchAsset) {
  const saved = path.join(cache, expected)
  const existing = await verifiedFile(saved, expected)
  if (existing) return existing

  const response = await fetchAsset(raw + name, {
    redirect: 'error',
    signal: AbortSignal.timeout(3500)
  })
  if (!response.ok || !response.body) throw Error('Default Skill download failed.')
  const chunks = []
  let length = 0
  for await (const chunk of response.body) {
    length += chunk.length
    if (length > assetLimit) throw Error('Default Skill download exceeds its size limit.')
    chunks.push(chunk)
  }
  const data = Buffer.concat(chunks, length)
  if (digest(data) !== expected) throw Error('Default Skill integrity check failed.')

  const stage = await fs.mkdtemp(path.join(cache, '.download-'))
  try {
    const file = path.join(stage, 'content')
    await fs.writeFile(file, data, { mode: 0o600 })
    try {
      await fs.rename(file, saved)
    } catch (error) {
      if (!(await verifiedFile(saved, expected))) throw error
    }
  } finally {
    await fs.rm(stage, { recursive: true, force: true })
  }
  return data
}

function editorSkill(entry, upstream, id) {
  const lines = upstream.toString('utf8').split(/\r?\n/)
  const selected = entry.selection.map(([first, last]) => lines.slice(first - 1, last).join('\n').trim())
  const upstreamUrl = source + 'skills/' + entry.upstream + '/SKILL.md'
  return [
    '---', 'name: ' + id, 'description: ' + JSON.stringify(entry.description), '---', '',
    '# ' + entry.title, '',
    'Apply the editing guidance below with the AIYOUMOVIE editor tools in the current project.',
    'Discover the available tools first. Relevant tool names are ' + entry.tools.map(name => '`' + name + '`').join(', ') + '.',
    'Use begin_edit_plan for timeline changes, attach plan_id to edits when supported, and review the draft before submitting it. Wait for the user to confirm execution in AIYOUMOVIE.',
    'Use an approved editor export for delivery. Report any checks that the available tools cannot verify.',
    'The accompanying upstream copy is reference material. Use the editor instead of commands or scripts in that copy.', '',
    '## AIYOUMOVIE workflow', '', ...entry.workflow.map((step, index) => (index + 1) + '. ' + step), '',
    '## Upstream editing guidance', '', selected.join('\n\n'), '',
    'Adapted from [' + entry.upstream + '](' + upstreamUrl + '). See the accompanying MIT license.', ''
  ].join('\n')
}

async function ownsLegacy(folder, id) {
  const entry = catalog.skills.find(value => id === 'aiyoumovie-default-' + value.upstream)
  if (!entry || (await fs.readdir(folder)).sort().join(',') !== 'LICENSE,SKILL.md,UPSTREAM.md') return false
  const [upstream, licenseText] = await Promise.all([
    verifiedFile(path.join(folder, 'UPSTREAM.md'), entry.sha256),
    verifiedFile(path.join(folder, 'LICENSE'), catalog.licenseSha256)
  ])
  if (!upstream || !licenseText) return false
  const installed = path.join(folder, 'SKILL.md')
  return Boolean(await verifiedFile(installed, digest(editorSkill(entry, upstream, id))) ||
    await verifiedFile(installed, entry.previousSkillSha256))
}

async function signingKey() {
  const bundled = path.join(__dirname, 'ActivationSigningPublicKey.txt')
  return (await stat(bundled))?.isFile() ? bundled : path.join(__dirname, '..', 'ActivationSigningPublicKey.txt')
}

function updateCloudEditingSkills(cache, agentsHomes, signingKeyPath, fetchAsset = globalThis.fetch, signal) {
  return updateCloudSkills(cache, agentsHomes, signingKeyPath, ownsLegacy, fetchAsset, signal)
}

async function installDefaultEditingSkills(cache, agentsHome, fetchAsset = globalThis.fetch) {
  const cloud = await installCachedCloudSkills(cache, agentsHome, await signingKey(), ownsLegacy).catch(() => undefined)
  if (cloud) return cloud
  const result = { installed: 0, present: 0, unavailable: 0 }
  const skills = path.join(agentsHome, 'skills')
  await directory(agentsHome)
  await directory(skills)
  const pending = []
  for (const entry of catalog.skills) {
    const id = 'aiyoumovie-default-' + entry.upstream
    const target = path.join(skills, id)
    const existing = await stat(target)
    if (!existing) pending.push({ entry, id, upgrade: false })
    else if (existing.isDirectory() && await verifiedFile(path.join(target, 'SKILL.md'), entry.previousSkillSha256)) {
      pending.push({ entry, id, upgrade: true })
    } else result.present++
  }
  if (!pending.length) return result
  await directory(cache)

  let sharedLicense
  const getLicense = () => sharedLicense ??= asset(cache, 'LICENSE', catalog.licenseSha256, fetchAsset)
  const outcomes = await Promise.allSettled(pending.map(async ({ entry, id, upgrade }) => {
    const target = path.join(skills, id)
    const upstream = () => asset(cache, 'skills/' + entry.upstream + '/SKILL.md', entry.sha256, fetchAsset)
    if (upgrade) {
      const [original, licenseText] = await Promise.all([
        verifiedFile(path.join(target, 'UPSTREAM.md'), entry.sha256),
        verifiedFile(path.join(target, 'LICENSE'), catalog.licenseSha256)
      ])
      if (!original || !licenseText) return 'present'
      const stage = await fs.mkdtemp(path.join(agentsHome, '.default-skill-'))
      try {
        const file = path.join(stage, 'SKILL.md')
        const installed = path.join(target, 'SKILL.md')
        await fs.writeFile(file, editorSkill(entry, original, id), { mode: 0o600 })
        if (!(await verifiedFile(installed, entry.previousSkillSha256))) return 'present'
        await fs.rename(file, installed)
        return 'installed'
      } finally {
        await fs.rm(stage, { recursive: true, force: true })
      }
    }
    const [original, licenseText] = await Promise.all([
      upstream(),
      getLicense()
    ])
    const stage = await fs.mkdtemp(path.join(agentsHome, '.default-skill-'))
    try {
      await Promise.all([
        fs.writeFile(path.join(stage, 'SKILL.md'), editorSkill(entry, original, id), { mode: 0o600 }),
        fs.writeFile(path.join(stage, 'UPSTREAM.md'), original, { mode: 0o600 }),
        fs.writeFile(path.join(stage, 'LICENSE'), licenseText, { mode: 0o600 })
      ])
      if (await stat(target)) return 'present'
      try {
        await fs.rename(stage, target)
        return 'installed'
      } catch (error) {
        if (await stat(target)) return 'present'
        throw error
      }
    } finally {
      await fs.rm(stage, { recursive: true, force: true })
    }
  }))
  for (const outcome of outcomes) {
    if (outcome.status === 'fulfilled') result[outcome.value]++
    else result.unavailable++
  }
  return result
}

if (require.main === module) {
  const [first, second, ...rest] = process.argv.slice(2)
  if (first === '--update-cloud' && second && path.isAbsolute(second) && rest.every(folder => path.isAbsolute(folder))) {
    const task = new AbortController()
    const cancel = () => task.abort()
    const input = createInterface({ input:process.stdin, terminal:false })
    input.on('line', line => { if (line === 'cancel') cancel() })
    process.on('SIGINT', cancel)
    process.on('SIGTERM', cancel)
    signingKey().then(key => updateCloudEditingSkills(second, rest, key, globalThis.fetch, task.signal))
      .then(result => console.log(JSON.stringify(result)))
      .catch(() => { process.exitCode = task.signal.aborted ? 130 : 1 })
      .finally(() => {
        input.close()
        process.off('SIGINT', cancel)
        process.off('SIGTERM', cancel)
      })
  } else if (!first || !second || !path.isAbsolute(first) || !path.isAbsolute(second)) {
    process.exitCode = 1
  } else {
    installDefaultEditingSkills(first, second)
      .then(result => console.log(JSON.stringify(result)))
      .catch(() => {
        console.log(JSON.stringify({ installed: 0, present: 0, unavailable: catalog.skills.length }))
      })
  }
}

module.exports = { installDefaultEditingSkills, updateCloudEditingSkills }
