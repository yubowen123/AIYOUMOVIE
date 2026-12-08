'use strict'

const { execFile } = require('node:child_process')
const fs = require('node:fs/promises')
const { createRequire } = require('node:module')
const path = require('node:path')
const { promisify } = require('node:util')

const run = promisify(execFile)
const windows = process.platform === 'win32'
const profileFiles = ['package.json', 'package-lock.json', 'movie.patch.yml', 'movie-web.patch.yml', 'movie-web.mjs']
const dshPackage = '@deepseek-ai/dsh'
const registry = 'https://registry.npmjs.org'

const stopping = new AbortController()
function stop() { stopping.abort() }
process.on('SIGINT', stop)
process.on('SIGTERM', stop)

function installationEnvironment(scratch) {
  const systemRoot = process.env.SystemRoot || 'C:\\Windows'
  const environment = {
    HOME: scratch, USERPROFILE: scratch, APPDATA: scratch, LOCALAPPDATA: scratch,
    DSH_HOME: scratch, TEMP: scratch, TMP: scratch, TMPDIR: scratch,
    PATH: windows ? path.join(systemRoot, 'System32') : '/usr/bin:/bin',
  }
  if (windows) environment.SystemRoot = systemRoot
  for (const key of ['HTTPS_PROXY', 'HTTP_PROXY', 'NO_PROXY', 'https_proxy', 'http_proxy', 'no_proxy']) {
    if (process.env[key]) environment[key] = process.env[key]
  }
  return environment
}

async function readJSON(file) {
  return JSON.parse(await fs.readFile(file, 'utf8'))
}

async function checkRegistryLock() {
  const manifest = await readJSON(path.join(__dirname, 'package.json'))
  const lock = await readJSON(path.join(__dirname, 'package-lock.json'))
  const expectedVersion = manifest.dependencies[dshPackage]
  if (lock.lockfileVersion !== 3 || !expectedVersion ||
      lock.packages[`node_modules/${dshPackage}`]?.version !== expectedVersion) {
    throw new Error('The DSH package manifest and lockfile do not agree.')
  }
  for (const [name, entry] of Object.entries(lock.packages)) {
    if (!name) continue
    const source = new URL(entry.resolved)
    if (!name.startsWith('node_modules/') || source.origin !== registry || source.username || source.password ||
        !/^sha512-[A-Za-z0-9+/]+={0,2}$/.test(entry.integrity || '') || entry.link) {
      throw new Error('The DSH lockfile contains an unverified package source.')
    }
  }
  return expectedVersion
}

async function editRegistration(file, original, replacement) {
  const source = await fs.readFile(file, 'utf8')
  const first = source.indexOf(original)
  if (first === -1 || source.indexOf(original, first + original.length) !== -1) {
    throw new Error(`The locked DSH provider has an unexpected format: ${path.basename(path.dirname(file))}.`)
  }
  await fs.writeFile(file, source.replace(original, replacement))
}

async function removeBundledSkills(runtime) {
  const deepseek = path.join(runtime, 'node_modules', '@deepseek-ai')
  for (const [name, call] of [
    ['dsh-creation-recommendations', 'registerCreationSkill(ctx);'],
    ['dsh-plugin-recommendations', 'registerOfficialPluginsSkill(this.ctx);'],
    ['dsh-sandbox-local', 'registerAclDiagnosisSkill(skillsCtx);'],
  ]) {
    await editRegistration(path.join(deepseek, name, 'lib/index.js'), call, '/* Optional Skill omitted. */')
  }
  for (const [name, provider] of [
    ['dsh-web-app', 'dsh-skill-office'],
    ['dsh-sdk-app', 'dsh-skill-office'],
    ['dsh-experimental-badge-skill-bundle', 'dsh-skill-badge'],
  ]) {
    const entry = `      name: '@deepseek-ai/${provider}'\n`
    await editRegistration(path.join(deepseek, name, 'cordis.patch.yml'), entry, `${entry}      disabled: true\n`)
  }
  for (const directory of [
    'dsh-agent-preset/skills', 'dsh-creation-recommendations/skills',
    'dsh-plugin-recommendations/skills', 'dsh-skill-office/assets/office',
    'dsh-skill-badge/assets', 'dsh-sandbox-windows-acl/assets/diagnose-windows-sandbox-acl',
  ]) {
    await fs.rm(path.join(deepseek, directory), { recursive: true, force: true })
  }
}

async function omitDocumentationExamples(runtime) {
  // The locked AWS type declarations contain four credential-shaped examples.
  const types = path.join(runtime, 'node_modules/@aws-sdk/nested-clients/dist-types/submodules')
  for (const file of [
    'sso-oidc/commands/CreateTokenCommand.d.ts',
    'sts/commands/AssumeRoleCommand.d.ts',
    'sts/commands/AssumeRoleWithWebIdentityCommand.d.ts',
  ]) {
    const declaration = path.join(types, file)
    const contents = await fs.readFile(declaration, 'utf8')
    const lines = contents.split('\n').filter(line => !(
      line.trimStart().startsWith('*') &&
      /\b(?:AKIA[A-Z0-9]{16}|clientSecret\s*[:=]\s*["'][A-Za-z0-9_.=-]{24,}["'])/.test(line)
    ))
    await fs.writeFile(declaration, lines.join('\n'))
  }
}

async function checkRuntime(runtime, expectedVersion) {
  const installed = await readJSON(path.join(runtime, 'node_modules/.package-lock.json'))
  const dsh = `node_modules/${dshPackage}`
  if (!installed.packages || installed.packages[dsh]?.version !== expectedVersion) {
    throw new Error('The installed DSH package does not match the expected version.')
  }
  // The npm tree records the entries selected for this platform, including nested peers.
  // Check their manifests as well as loading the provider SDKs most often needed at workbench startup.
  const packages = Object.keys(installed.packages)
  for (let i = 0; i < packages.length; i += 32) {
    stopping.signal.throwIfAborted()
    await Promise.all(packages.slice(i, i + 32).map(async name => {
      if (!name.startsWith('node_modules/') || name.split('/').some(part => !part || part === '..' || part === '.')
          || /[\\:]/.test(name)) throw new Error('Invalid path in installed DSH manifest.')
      await fs.access(path.join(runtime, name, 'package.json'))
    }))
  }
  await fs.access(path.join(runtime, dsh, 'lib/bin.js'))
  // Resolve from this Editor's installed tree without reading the user's own DSH profile.
  const load = createRequire(path.join(runtime, 'package.json'))
  load('openai')
  load('@anthropic-ai/sdk')
}

async function install(npm, runtime, cache) {
  if (![npm, runtime, cache].every(file => file && path.isAbsolute(file))) {
    throw new Error('Pass absolute paths for npm-cli.js, the staged runtime, and the package cache.')
  }
  // npm computes dependency paths using the filesystem's canonical package root.
  npm = await fs.realpath(npm)
  runtime = await fs.realpath(runtime)
  const node = path.join(runtime, 'bin', windows ? 'node.exe' : 'node')
  const entries = await fs.readdir(runtime)
  if (entries.some(entry => entry !== 'bin' && entry !== 'Node-LICENSE')) {
    throw new Error('Choose a new directory for the staged DSH runtime.')
  }
  await fs.access(node)
  await fs.mkdir(cache, { recursive: true, mode: 0o700 })
  const expectedVersion = await checkRegistryLock()
  await Promise.all(profileFiles.map(file => fs.copyFile(path.join(__dirname, file), path.join(runtime, file))))
  await fs.cp(path.join(__dirname, 'movie-skills'), path.join(runtime, 'movie-skills'), { recursive: true })
  const scratch = await fs.mkdtemp(path.join(path.dirname(runtime), '.dsh-install-'))
  const options = { cwd: scratch, env: installationEnvironment(scratch), signal: stopping.signal,
    windowsHide: true, maxBuffer: 8 * 1024 * 1024 }
  try {
    const userConfig = path.join(scratch, 'npm-user.config')
    const globalConfig = path.join(scratch, 'npm-global.config')
    await Promise.all([fs.writeFile(userConfig, ''), fs.writeFile(globalConfig, '')])
    process.stdout.write('dependencies\n')
    try {
      await run(process.execPath, [
        npm, 'ci', '--prefix', runtime, '--omit=dev', '--ignore-scripts', '--bin-links=false',
        '--no-audit', '--no-fund', '--cache', cache, '--prefer-offline', '--logs-max=0',
        '--userconfig', userConfig, '--globalconfig', globalConfig,
        '--fetch-retries=2', '--fetch-timeout=90000', `--registry=${registry}/`,
      ], { ...options, timeout: 15 * 60 * 1000 })
    } catch {
      stopping.signal.throwIfAborted()
      throw new Error('Could not download the locked DSH packages from the npm registry.')
    }
    process.stdout.write('verify\n')
    await removeBundledSkills(runtime)
    await omitDocumentationExamples(runtime)
    const cli = path.join(runtime, 'node_modules', dshPackage, 'lib/bin.js')
    const version = await run(node, [cli, '--version'], { ...options, timeout: 60 * 1000 })
    if (version.stdout.trim() !== expectedVersion) {
      throw new Error('The downloaded DSH runtime reported an unexpected version.')
    }
    await checkRuntime(runtime, expectedVersion)
  } finally {
    await fs.rm(scratch, { recursive: true, force: true, maxRetries: 3 })
  }
}

async function main() {
  if (process.argv[2] === '--check') {
    const runtime = process.argv[3]
    if (!runtime || !path.isAbsolute(runtime)) throw new Error('Pass an absolute DSH runtime path.')
    const manifest = await readJSON(path.join(__dirname, 'package.json'))
    return checkRuntime(runtime, manifest.dependencies[dshPackage])
  }
  return install(process.argv[2], process.argv[3], process.argv[4])
}

main().catch(() => {
  // npm diagnostics can contain local paths and registry proxy details.
  console.error(stopping.signal.aborted ? 'DSH setup stopped.' : 'DSH setup or verification failed.')
  process.exitCode = 1
}).finally(() => {
  process.removeListener('SIGINT', stop)
  process.removeListener('SIGTERM', stop)
})
