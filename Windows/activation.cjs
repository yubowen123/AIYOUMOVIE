'use strict'

const fs = require('node:fs/promises')
const path = require('node:path')
const { createHash, createPublicKey, randomUUID, verify: verifySignature } = require('node:crypto')
const { performance } = require('node:perf_hooks')

const ACTIVATION_ORIGIN = 'https://movie-activate.glimmervibe.cn'
const supportedScopes = new Set(['projects', 'editing', 'media', 'export', 'agent'])
const grantSeconds = 14400
const clockTolerance = 120
const tokenPattern = /^[A-Za-z0-9_-]{32,192}$/
const rejectedCredential = error => error?.status === 401 || error?.status === 403
const mask = label => typeof label === 'string' ? label.slice(0, 100) : ''
const malformedResponse = () => Object.assign(new Error('Invalid activation response.'), { code:'INVALID_RESPONSE' })
const invalidInput = () => Object.assign(new Error('Invalid activation input.'), { code:'INPUT_INVALID' })

const accountErrors = {
  INVALID_CREDENTIALS:'invalidCredentials',
  INPUT_INVALID:'invalidInput',
  ACCESS_REVOKED:'revoked',
  RATE_LIMITED:'rateLimited',
  INVALID_RESPONSE:'verification'
}

function identityFields({ phone, email }) {
  if (email === undefined && typeof phone === 'string' && /^(?:\+86)?1[3-9]\d{9}$/.test(phone.trim())) {
    return { phone:phone.trim() }
  }
  if (phone === undefined && typeof email === 'string' && /^(?=.{3,254}$)[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim())) {
    return { email:email.trim() }
  }
  throw invalidInput()
}

function passwordField(password) {
  if (typeof password !== 'string' || !/^(?=.{1,256}$)[^\x00-\x1f\x7f]+$/.test(password)) throw invalidInput()
  return password
}

function decodeSegment(segment) {
  if (!/^[A-Za-z0-9_-]+$/.test(segment)) throw Error('Invalid activation signature.')
  const bytes = Buffer.from(segment, 'base64url')
  if (bytes.toString('base64url') !== segment) throw Error('Invalid activation signature.')
  return bytes
}

async function readSigningKey(filename) {
  const info = await fs.stat(filename)
  if (!info.isFile() || info.size > 128) throw Error('Invalid activation verification key.')
  const raw = decodeSegment((await fs.readFile(filename, 'utf8')).trim())
  if (raw.length !== 32) throw Error('Invalid activation verification key.')
  const prefix = Buffer.from('302a300506032b6570032100', 'hex')
  return createPublicKey({ key:Buffer.concat([prefix, raw]), format:'der', type:'spki' })
}

function verifyGrant(compact, token, key, now = Date.now()) {
  if (typeof compact !== 'string' || compact.length > 1536) throw Error('Missing activation grant.')
  const parts = compact.split('.')
  if (parts.length !== 2) throw Error('Invalid activation grant.')
  const [encoded, signed] = parts
  const payload = decodeSegment(encoded)
  const signature = decodeSegment(signed)
  if (signature.length !== 64 || !verifySignature(null, Buffer.from(encoded), key, signature)) {
    throw Error('Invalid activation signature.')
  }
  const claims = JSON.parse(payload.toString('utf8'))
  const device = createHash('sha256').update(token, 'utf8').digest('hex')
  const seconds = Math.floor(now / 1000)
  if (claims?.v !== 1 || claims.aud !== 'aiyoumovie-desktop' || claims.device !== device ||
      !Number.isSafeInteger(claims.iat) || !Number.isSafeInteger(claims.exp) ||
      claims.iat > seconds + clockTolerance || claims.exp <= seconds ||
      claims.exp <= claims.iat || claims.exp - claims.iat > grantSeconds ||
      !Array.isArray(claims.scopes) || !claims.scopes.length || claims.scopes.length > supportedScopes.size ||
      claims.scopes.some(scope => !supportedScopes.has(scope)) || new Set(claims.scopes).size !== claims.scopes.length) {
    throw Error('Invalid activation grant.')
  }
  return { expires:claims.exp * 1000, scopes:new Set(claims.scopes) }
}

function createActivation({ directory, credentials, signingKeyPath, fetchURL = fetch, onChange = () => {} }) {
  const tokenFile = path.join(directory, 'activation.bin')
  let signingKey
  let deviceToken
  let approvedDevice
  let signingOut = false
  let state = { phase: 'checking' }
  let tail = Promise.resolve()
  let grant
  let expiryTimer

  function clearGrant() {
    clearTimeout(expiryTimer)
    grant = undefined
  }

  function permits(scope) {
    return !signingOut && state.phase === 'active' && grant?.expires > Date.now() &&
      grant.deadline > performance.now() && (scope === undefined || grant.scopes.has(scope))
  }

  function set(next) {
    if (signingOut && next.phase === 'active') return state
    if (next.phase !== 'active') clearGrant()
    state = next
    onChange(next)
    return next
  }

  function queue(action) {
    const job = tail.then(action)
    tail = job.catch(() => {})
    return job
  }

  async function request(route, body, token) {
    const headers = { Accept: 'application/json' }
    if (body !== undefined) headers['Content-Type'] = 'application/json'
    if (token) headers.Authorization = 'Bearer ' + token
    const result = await fetchURL(ACTIVATION_ORIGIN + '/v1/' + route, {
      method: body === undefined ? 'GET' : 'POST',
      headers, body: JSON.stringify(body), redirect: 'error',
      credentials: 'omit', cache: 'no-store', signal: AbortSignal.timeout(12000)
    })
    const declined = code => Object.assign(new Error('Activation request declined.'), { status:result.status, code })
    if (!result.ok && !result.headers.get('content-type')?.includes('application/json')) {
      void result.body?.cancel().catch(() => {})
      throw declined()
    }
    if (!result.body) throw malformedResponse()
    const reader = result.body.getReader()
    let size = 0
    const parts = []
    while (true) {
      const { value, done } = await reader.read()
      if (done) break
      size += value.byteLength
      if (size > 16384) {
        void reader.cancel().catch(() => {})
        throw malformedResponse()
      }
      parts.push(value)
    }
    let data
    try { data = JSON.parse(Buffer.concat(parts).toString('utf8')) }
    catch { throw malformedResponse() }
    if (!data || typeof data !== 'object' || Array.isArray(data)) throw malformedResponse()
    if (!result.ok) throw declined(typeof data.code === 'string' ? data.code : undefined)
    return data
  }

  function assertStorage() {
    if (!credentials.isEncryptionAvailable() ||
        (process.platform === 'linux' && credentials.getSelectedStorageBackend() === 'basic_text')) {
      throw Error('Secure credential storage is unavailable.')
    }
  }

  async function save(value) {
    assertStorage()
    const encrypted = credentials.encryptString(value)
    const temporary = tokenFile + '.' + randomUUID()
    try {
      await fs.writeFile(temporary, encrypted, { flag: 'wx', mode: 0o600 })
      await fs.rename(temporary, tokenFile)
    } finally { await fs.rm(temporary, { force: true }).catch(() => {}) }
  }

  async function load() {
    const info = await fs.stat(tokenFile).catch(error => {
      if (error.code !== 'ENOENT') throw error
    })
    if (!info) return
    assertStorage()
    if (!info.isFile() || info.size > 8192) throw Error('Invalid encrypted credential.')
    const token = credentials.decryptString(await fs.readFile(tokenFile))
    if (!tokenPattern.test(token)) throw Error('Invalid device credential.')
    return token
  }

  async function forget() {
    clearGrant()
    const token = deviceToken
    deviceToken = undefined
    try {
      await fs.rm(tokenFile, { force: true })
      return { token, removed: true }
    } catch { return { token, removed: false } }
  }

  async function validGrant(reply, token) {
    signingKey ??= await readSigningKey(signingKeyPath)
    const valid = verifyGrant(reply.grant, token, signingKey)
    if (!valid.scopes.has('projects')) throw Error('Project authorization is missing.')
    return valid
  }

  function allow(valid, accountLabel) {
    if (signingOut) return state
    clearGrant()
    const lifetime = Math.max(0, valid.expires - Date.now())
    grant = { ...valid, deadline:performance.now() + lifetime }
    expiryTimer = setTimeout(() => set({ phase:'offline' }), lifetime)
    expiryTimer.unref()
    return set({ phase:'active', accountLabel:mask(accountLabel) })
  }

  async function verify() {
    if (!deviceToken) {
      try { deviceToken = await load() }
      catch { return set({ phase: 'storage' }) }
    }
    if (!deviceToken) return set({ phase: 'locked' })
    let result
    try { result = await request('device/status', {}, deviceToken) }
    catch (error) {
      if (error.code === 'INVALID_RESPONSE') return set({ phase:'verification' })
      if (!rejectedCredential(error)) return permits() ? state : set({ phase:'offline' })
    }
    if (result?.active === true) {
      if (signingOut) return state
      try { return allow(await validGrant(result, deviceToken), result.accountLabel) }
      catch { return set({ phase:'verification' }) }
    }
    if (result && result.active !== false) return set({ phase:'verification' })
    await forget()
    return set({ phase: 'revoked' })
  }

  function check() {
    return queue(async () => {
      if (approvedDevice) return state
      return verify()
    })
  }

  async function config() {
    try {
      const reply = await request('desktop/config')
      if (!['phone', 'email'].includes(reply.mode)) throw malformedResponse()
      return { mode:reply.mode }
    } catch (error) { return { notice:accountErrors[error.code] || 'offline' } }
  }

  function login(data) {
    return queue(async () => {
      if (permits() || signingOut || approvedDevice) return state
      try { assertStorage() }
      catch { return set({ phase:'storage' }) }
      try {
        const fields = identityFields(data)
        fields.password = passwordField(data.password)
        const reply = await request('desktop/login', fields)
        if (reply.state === 'activation_required') {
          return set({ phase:'locked', notice:'loginRolloutPending' })
        }
        return await acceptDevice(reply)
      } catch (error) {
        return set({ phase:'locked', notice:accountErrors[error.code] || 'offline' })
      }
    })
  }

  async function acceptDevice(reply) {
    const token = reply.deviceToken
    if (reply.state !== 'active' || typeof token !== 'string' || !tokenPattern.test(token)) throw malformedResponse()
    let valid
    try { valid = await validGrant(reply, token) }
    catch { throw malformedResponse() }
    // Once the server has approved a device, keep its token only in main memory
    // until the OS-backed credential write succeeds.
    approvedDevice = { token, valid, accountLabel:reply.accountLabel }
    return finish()
  }

  async function finish() {
    const { token, valid, accountLabel } = approvedDevice
    try { await save(token) }
    catch { return set({ phase:'storage', canRetrySave:true }) }
    deviceToken = token
    approvedDevice = undefined
    if (valid.expires <= Date.now()) return verify()
    return allow(valid, accountLabel)
  }

  function retry() {
    return queue(() => approvedDevice ? finish() : verify())
  }

  function cancel() {
    return queue(async () => {
      if (!approvedDevice) return state
      const { token } = approvedDevice
      approvedDevice = undefined
      await request('device/logout', {}, token).catch(() => {})
      return set({ phase: 'locked' })
    })
  }

  function logout() {
    if (signingOut) return tail
    signingOut = true
    set({ phase: 'locked' })
    return queue(async () => {
      try {
        approvedDevice = undefined
        const { token, removed } = await forget()
        try { if (token) await request('device/logout', {}, token) }
        catch (error) {
          if (!removed && !rejectedCredential(error)) return set({ phase: 'storage' })
        }
        return set({ phase: 'locked' })
      } finally { signingOut = false }
    })
  }

  function reset() {
    return queue(async () => {
      if (state.phase !== 'storage' || approvedDevice) return state
      const { removed } = await forget()
      return set({ phase: removed ? 'locked' : 'storage' })
    })
  }

  return { get active() { return permits() }, permits, snapshot: () => state, config,
    check, login, retry, cancel, logout, reset }
}

module.exports = { createActivation, verifyGrant }
