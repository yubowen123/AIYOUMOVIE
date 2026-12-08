'use strict'

const labels = {
  loginTitle: ['登录 AIYOUMOVIE', 'Sign in to AIYOUMOVIE'],
  registerTitle: ['注册 AIYOU 账号', 'Create an AIYOU account'],
  loginDescription: ['使用 AIYOU 账号继续。', 'Continue with your AIYOU account.'],
  login: ['登录', 'Sign in'],
  register: ['注册', 'Register'],
  returnToLogin: ['返回登录', 'Back to sign in'],
  accountMode: ['账号操作', 'Account action'],
  phone: ['AIYOU 手机号', 'AIYOU mobile number'],
  email: ['AIYOU 邮箱', 'AIYOU email address'],
  password: ['密码', 'Password'],
  registerGuideTitle: ['在微信注册', 'Register in WeChat'],
  registerQR: ['微信公众号「Glimmer光波」二维码', 'Glimmer光波 WeChat official account QR code'],
  registerWeChatHint: ['微信扫码关注公众号「Glimmer光波」，发送 AIYOUMOVIE。', 'Scan with WeChat to follow the Glimmer光波 official account, then send AIYOUMOVIE.'],
  registerReplyHint: ['打开回复里的链接，用手机号注册。', 'Open the link in the reply and register with your mobile number.'],
  registerNextHint: ['注册后回到软件，用同一个账号登录。', 'Return to the app and sign in with the same account.'],
  switchAccount: ['切换账号', 'Switch account'],
  retry: ['重试', 'Retry'],
  reset: ['清除本机凭据', 'Clear local credentials'],
  checking: ['正在检查此设备的授权状态…', 'Checking this device’s authorization…'],
  submitting: ['正在处理…', 'Working…'],
  revoked: ['此设备或账号的授权不可用。', 'Authorization for this device or account is unavailable.'],
  offline: ['无法连接账号服务，请检查网络后重试。', 'Could not reach the account service. Check your connection and retry.'],
  verification: ['无法验证此设备的授权凭证，请重试。', 'Could not verify this device’s authorization. Please retry.'],
  invalidCredentials: ['账号或密码错误，请核对后重试。', 'Check your account and password and try again.'],
  invalidInput: ['请检查输入格式后重试。', 'Check the information you entered and try again.'],
  rateLimited: ['操作过于频繁，请稍后重试。', 'Too many attempts. Try again later.'],
  loginRolloutPending: ['账号服务正在升级，请稍后重新登录。', 'The account service is being updated. Please sign in again shortly.'],
  storage: ['无法保存系统安全凭据。请检查 Windows 账户后重试。', 'Could not access secure credential storage. Check your Windows account and retry.'],
  active: ['设备已授权，正在打开剪辑台…', 'Device authorized. Opening the editor…'],
  failed: ['操作未完成，请重试。', 'The operation could not be completed. Please retry.']
}

const byId = id => document.getElementById(id)
const call = (method, args) => window.movie.call(method, args)
const loginPhases = new Set(['locked', 'offline', 'revoked', 'verification'])
let language = 'zh'
let state = { phase:'checking' }
let config
let loadingConfig = false
let registering = false
let busy = false
let notice
const t = key => labels[key]?.[language === 'en' ? 1 : 0] ?? ''

function render() {
  document.documentElement.lang = language === 'en' ? 'en' : 'zh-Hans'
  document.querySelectorAll('[data-label]').forEach(node => { node.textContent = t(node.dataset.label) })
  const toggle = byId('activationLanguage')
  toggle.textContent = language === 'en' ? '简体中文' : 'English'
  toggle.lang = language === 'en' ? 'zh-Hans' : 'en'
  const auth = loginPhases.has(state.phase)
  const register = auth && registering
  byId('activationTitle').textContent = t(register ? 'registerTitle' : 'loginTitle')
  const description = byId('activationDescription')
  description.hidden = !auth || register
  description.textContent = t('loginDescription')
  byId('authentication').hidden = !auth
  byId('authenticationModes').setAttribute('aria-label', t('accountMode'))
  byId('modeLogin').setAttribute('aria-pressed', String(!register))
  byId('modeRegister').setAttribute('aria-pressed', String(register))
  byId('authenticationForm').hidden = register || !config
  byId('registrationGuide').hidden = !register
  const identity = byId('identity')
  const identityMode = config?.mode ?? 'phone'
  const inputType = identityMode === 'phone' ? 'tel' : 'email'
  if (identity.type !== inputType) identity.type = inputType
  if (identityMode === 'phone') identity.pattern = '(?:[+]86)?1[3-9][0-9]{9}'
  else identity.removeAttribute('pattern')
  identity.maxLength = identityMode === 'phone' ? 14 : 254
  byId('identityLabel').textContent = t(identityMode)
  byId('registrationWeChatQR').alt = t('registerQR')
  const message = busy || (loadingConfig && !register) ? 'submitting'
    : register ? undefined : notice || state.notice || state.phase
  const status = byId('activationStatus')
  status.textContent = t(message)
  status.hidden = !status.textContent
  status.classList.toggle('problem', !['active', 'checking', 'submitting'].includes(message))
  byId('activationRetry').hidden = register || loadingConfig ||
    (!['offline', 'storage', 'verification'].includes(state.phase) && !(auth && !config))
  byId('activationCancel').hidden = !state.canRetrySave
  byId('activationReset').hidden = state.phase !== 'storage' || state.canRetrySave
  for (const control of document.querySelectorAll('.activation-card button, .activation-card input')) control.disabled = busy
}

function apply(next) {
  const changed = next.phase !== state.phase
  state = next
  if (changed) {
    notice = undefined
    clearSecrets()
    if (state.phase === 'locked') registering = false
  }
  render()
  if (!config && loginPhases.has(state.phase)) void loadConfig()
}

async function run(action) {
  if (busy) return
  busy = true
  notice = undefined
  render()
  try { await action() }
  catch { notice = 'failed' }
  finally { busy = false; render() }
}

async function loadConfig() {
  if (loadingConfig) return
  loadingConfig = true
  render()
  try {
    const value = await call('activationConfig')
    if (value.notice) notice = value.notice
    else config = value
  } catch {
    notice = 'failed'
  } finally {
    loadingConfig = false
    render()
  }
}

function clearSecrets() {
  byId('password').value = ''
}

function clearNotice() {
  state = { ...state, notice:undefined }
  notice = undefined
}

function showAccountMode(registration) {
  if (registering === registration || busy) return
  registering = registration
  clearNotice()
  clearSecrets()
  render()
}

byId('modeLogin').addEventListener('click', () => showAccountMode(false))
byId('modeRegister').addEventListener('click', () => showAccountMode(true))
byId('returnToLogin').addEventListener('click', () => {
  showAccountMode(false)
  byId(config ? 'identity' : 'modeLogin').focus()
})
byId('identity').addEventListener('input', () => { clearNotice(); render() })

byId('authenticationForm').addEventListener('submit', event => {
  event.preventDefault()
  if (!config || busy || registering) return
  const args = { [config.mode]:byId('identity').value.trim(), password:byId('password').value }
  byId('password').value = ''
  void run(async () => apply(await call('activationLogin', args)))
})

byId('activationRetry').addEventListener('click', () => run(async () => {
  if (state.phase === 'storage' || ['offline', 'verification'].includes(state.phase)) apply(await call('activationRetry'))
  if (!config && loginPhases.has(state.phase)) await loadConfig()
}))

for (const [id, method] of [['activationCancel', 'activationCancel'], ['activationReset', 'activationReset']]) {
  byId(id).addEventListener('click', () => run(async () => {
    apply(await call(method))
    if (!config && loginPhases.has(state.phase)) await loadConfig()
  }))
}

byId('activationLanguage').addEventListener('click', async () => {
  try { language = await call('activationLanguage', { language:language === 'en' ? 'zh' : 'en' }) }
  catch { notice = 'failed' }
  render()
})
window.movie.on('activation', apply)
call('activationState').then(value => {
  language = value.language
  apply(value)
}).catch(() => { notice = 'failed'; render() })
