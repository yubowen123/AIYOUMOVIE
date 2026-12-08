'use strict'

const { app, BrowserWindow, WebContentsView, clipboard, dialog, ipcMain, protocol, shell, Menu, net, session, safeStorage } = require('electron')
const fs = require('node:fs')
const files = require('node:fs/promises')
const path = require('node:path')
const { Readable } = require('node:stream')
const { randomUUID } = require('node:crypto')
const { setTimeout: pause } = require('node:timers/promises')
const { createLibrary, manageTimeline, describeProject, duration, textValue, atomicWrite, copy, speechTargets, listLooks } = require('./editor.cjs')
const { createMedia } = require('./media.cjs')
const { createWorkbench } = require('./workbench.cjs')
const { createTranscriber } = require('./transcribe.cjs')
const { createComponents, speechModel } = require('./components.cjs')
const { sourceLength, transitions, reverseWindow } = require('./renderer/temporal.js')
const { applyColor } = require('./color.cjs')
const { createAudioLibrary, audioCredit, attributionText, projectAudioCredit } = require('./audio-library.cjs')
const { createActivation } = require('./activation.cjs')
const { createDeepSeekKeyStore } = require('./deepseek-key.cjs')
const { createUpdater } = require('./updates.cjs')

const APP_ID = 'com.aiyou.movie'
const appDir = __dirname
const win = process.platform === 'win32'
const resourceDir = app.isPackaged ? process.resourcesPath : (process.env.AIYOUMOVIE_DEV_RESOURCES || path.join(appDir, '..', 'AgentRuntime'))
if (app.isPackaged && win) {
  // Keep installs, versions and activation sessions on the same Windows user's project library.
  const profile = path.join(app.getPath('appData'), 'AIYOUMOVIE')
  fs.mkdirSync(profile, { recursive: true })
  app.setPath('userData', profile)
} else if (!app.isPackaged && process.env.AIYOUMOVIE_DEV_DATA) {
  app.setPath('userData', path.resolve(process.env.AIYOUMOVIE_DEV_DATA))
}
const userData = app.getPath('userData')
const projectDirectory = path.join(userData, 'Projects')
const preferencesFile = path.join(userData, 'preferences.json')
const activationSigningKeyPath = app.isPackaged ? path.join(resourceDir, 'ActivationSigningPublicKey.txt')
  : path.join(appDir, '..', 'Editroom', 'Resources', 'ActivationSigningPublicKey.txt')
const defaultEditingSkillInstaller = app.isPackaged ? path.join(appDir, 'InstallDefaultEditingSkills.cjs')
  : path.join(appDir, '..', 'Editroom', 'Resources', 'InstallDefaultEditingSkills.cjs')
const defaultEditingSkillCache = path.join(userData, 'Components', 'DefaultEditingSkills')
const deepSeekKey = createDeepSeekKeyStore(path.join(userData, 'deepseek-key.bin'), safeStorage)
const settingsDefaults = { language: 'zh', speechLanguage:'auto', workers: 6, speed: 2, cursor: 'arrow', follow: true, agentProvider: 'dsh' }
let settings = { ...settingsDefaults }
let editor
let currentPage
let screenTail = Promise.resolve()
let activationCleanup = Promise.resolve()
let verifyTimer
let workspaceActive = false
let project
let draftView
let workbench
let appUpdater
let agentView
let startingAgent
let updatingDefaultSkills
let agentGeneration = 0
let drawerVisible = false
let drawerBounds = { x: 0, y: 0, width: 0, height: 0 }
let editBatch
let renderTask
let exportTail = Promise.resolve()
let quitApproved = false
let undo = []
let redo = []
const plans = new Map()
const planRuns = new Map()
const exportJobs = new Set()
const previews = new Map()
const handles = new Map()
const coverHandles = new Map()
const library = createLibrary(projectDirectory)

const exportDir = () => path.join(app.getPath('videos'), 'AIYOUMOVIE')
const agentHome = path.join(userData, 'Agent')
const archived = projectId => path.join(agentHome, projectId, 'ChatCards.json')
const terminal = p => ['finished','failed'].includes(p.phase)
const assetPaths = new Map()
const expectedBuild = path.join(resourceDir, 'ffmpeg', win ? 'ffmpeg.exe' : 'ffmpeg')
const expectedProbe = path.join(resourceDir, 'ffmpeg', win ? 'ffprobe.exe' : 'ffprobe')
const ffmpeg = app.isPackaged ? expectedBuild : (process.env.AIYOUMOVIE_DEV_FFMPEG || 'ffmpeg')
const media = createMedia({
  ffmpeg,
  ffprobe: app.isPackaged ? expectedProbe : (process.env.AIYOUMOVIE_DEV_FFPROBE || 'ffprobe'),
  workDirectory: path.join(userData, 'Cache')
})
const audioLibrary = createAudioLibrary({
  directory:path.join(userData,'AudioLibrary'),
  catalogPath:app.isPackaged ? path.join(resourceDir,'AudioCatalog.json')
    : path.join(appDir,'..','Editroom','Resources','AudioCatalog.json'),
  fetchURL:(url, options) => net.fetch(url, options),
  probe:media.probe
})
let audioPreviewHandle
let audioPreviewSequence = 0
const speechRuntime = !app.isPackaged && process.env.AIYOUMOVIE_DEV_SPEECH
  ? process.env.AIYOUMOVIE_DEV_SPEECH : path.join(resourceDir, 'Speech')
const components = createComponents({
  directory: path.join(userData, 'Components'),
  agentSetup: path.join(resourceDir, 'AgentSetup'),
  devDSH: !app.isPackaged && path.join(resourceDir, 'staged'),
  devModel: !app.isPackaged && (process.env.AIYOUMOVIE_DEV_WHISPER_MODEL || path.join(speechRuntime, speechModel)),
  fetchURL: (url, options) => net.fetch(url, options),
  onDSHProgress: state => send('movie:agentSetup', state),
  resolveProxy: url => session.defaultSession.resolveProxy(url)
})

function componentProblem(error, subject) {
  const english = settings.language === 'en'
  if (error.code === 'network') return english
    ? 'The download failed. Check your internet connection and retry.' : '下载失败，请检查网络后重试。'
  if (error.code === 'integrity') return english
    ? 'The download did not pass verification. Please retry.' : '下载文件校验失败，请重试。'
  if (['EACCES', 'EPERM', 'ENOSPC'].includes(error.code)) return english
    ? 'The component could not be saved. Check available space and folder access, then retry.'
    : '组件无法保存，请检查剩余空间和文件夹权限后重试。'
  if (subject === 'speech') return english
    ? 'The speech model could not be prepared. Please retry.' : '无法准备语音模型，请重试。'
  return english
    ? 'DSH dependencies could not be installed. Check your connection to the npm registry and retry.'
    : 'DSH 依赖安装失败，请检查能否连接 npm 软件仓库后重试。'
}

const transcription = createTranscriber({
  ffmpeg,
  runtimeDirectory:speechRuntime,
  verifiedModel:app.isPackaged,
  getModel:async options => {
    try { return await components.getModel(options) }
    catch (error) {
      if (options.signal.aborted) throw error
      throw Error(componentProblem(error, 'speech'))
    }
  },
  workDirectory:path.join(userData, 'SpeechCache')
})
const speechTasks = new Set()

const activation = createActivation({
  directory: userData, credentials: safeStorage,
  signingKeyPath: activationSigningKeyPath,
  fetchURL: (url, options) => net.fetch(url, options),
  onChange: state => {
    if (workspaceActive && state.phase !== 'active') {
      workspaceActive = false
      activationCleanup = lockWorkspace()
    }
    if (!editor || editor.isDestroyed() || quitApproved) return
    if (state.phase === 'active' || currentPage === 'index.html') void syncActivationScreen().catch(() => app.quit())
    if (currentPage === 'activation.html') editor.webContents.send('movie:activation', state)
  }
})

app.setAppUserModelId(APP_ID)
protocol.registerSchemesAsPrivileged([{
  scheme: 'movie-media', privileges: { standard: true, secure: true, corsEnabled: true, stream: true, supportFetchAPI: true }
}])

function send(name, ...args) {
  if (activation.active && currentPage === 'index.html' && editor && !editor.isDestroyed()) editor.webContents.send(name, ...args)
}

function publishProject(isFinal = true) {
  if (!activation.permits('projects')) return
  send('movie:project', { project: editorProject(draftView || project), isFinal, undo: undo.length > 0, redo: redo.length > 0 })
}

function editorProject(value) {
  if (!value) return null
  const { speechCaptions, luts, coverId, ...visible } = value
  return { ...visible, luts:luts?.map(({id,name}) => ({id,name})), lookOptions:listLooks(value) }
}

function planCard(plan) {
  return { id:plan.id, session:plan.session, turn:plan.turn, provider:plan.provider, phase:plan.phase,
    goal:plan.goal, steps:plan.steps, message:plan.message, progress:plan.progress, result:plan.result }
}

function planCards() {
  return [...plans.values()].filter(p => p.provider !== 'opencode' && p.session && p.turn).slice(-24).map(planCard)
}

function openCodeCards() {
  const visible = [...plans.values()].filter(plan => plan.provider === 'opencode').reverse()
  const live = visible.filter(plan => !terminal(plan))
  const history = visible.filter(terminal).slice(0, 8)
  return [...live, ...history].map(plan => ({
    id: plan.id, phase: plan.phase, goal: plan.goal, stepCount: plan.steps.length,
    message: plan.message, progress: plan.progress,
  }))
}

function publishCards() {
  if (!activation.permits('agent')) return
  if (settings.agentProvider === 'opencode') {
    send('movie:agentPlans', openCodeCards())
    return
  }
  try { agentView?.webContents.send('movie:cards', planCards(), settings.language) } catch { /* View closed. */ }
}

async function archiveCard(projectId, plan) {
  if (plan.provider !== 'opencode' && (!plan.session || !plan.turn)) return
  const target = archived(projectId)
  await files.mkdir(path.dirname(target), { recursive: true })
  const saved = await files.readFile(target, 'utf8').then(JSON.parse).catch(() => null)
  const cards = Array.isArray(saved) ? saved : []
  await atomicWrite(target, [...cards.filter(card => card && terminal(card) && card.id !== plan.id), planCard(plan)].slice(-24))
}

function serial(action, allowLocked = false) {
  const job = editBatchTail.then(() => {
    if (!allowLocked) requireActivation()
    return action()
  })
  editBatchTail = job.catch(() => {})
  return job
}
let editBatchTail = Promise.resolve()

function requireActivation(scope) {
  if (activation.permits(scope)) return
  const english = settings.language === 'en'
  if (activation.active) {
    throw Error(english ? 'This feature is unavailable under the current authorization.' : '当前授权未开放此功能。')
  }
  throw Error(english ? 'Activate AIYOUMOVIE to continue.' : '请先激活 AIYOUMOVIE。')
}

function ensureProject() {
  requireActivation('projects')
  if (!project) throw Error('Open a project first.')
}

function ensureEditable(scope = 'editing') {
  requireActivation(scope)
  ensureProject()
  if (editBatch) throw Error('Wait for the editing batch to finish.')
}

async function update(projectCopy, recordUndo = true) {
  requireActivation('editing')
  const previous = project
  projectCopy.title = previous.title
  if (previous.coverId) projectCopy.coverId = previous.coverId
  else delete projectCopy.coverId
  projectCopy.revision = previous.revision + 1
  projectCopy.updatedAt = Date.now()
  await library.save(projectCopy)
  project = projectCopy
  if (recordUndo) {
    undo = [...undo.slice(-39), previous]
    redo = []
  }
  publishProject()
}

async function openProject(next) {
  if (next) requireActivation('projects')
  if (editBatch) throw Error('Wait for the editing batch to finish.')
  if (project?.id === next?.id) return editorProject(project)
  for (const task of speechTasks) task.abort()
  for (const plan of plans.values()) plan.audioControl?.abort()
  audioPreviewSequence++
  project = next
  draftView = undefined
  plans.clear()
  previews.clear()
  handles.clear()
  coverHandles.clear()
  assetPaths.clear()
  undo = []
  redo = []
  await clearAgent()
  if (next) {
    try {
      const archive = JSON.parse(await files.readFile(archived(next.id), 'utf8'))
      for (const card of archive.slice(-24)) {
        if (terminal(card)) plans.set(card.id, card)
      }
    } catch { /* A new project has no historical cards. */ }
    for (const run of planRuns.values()) if (run.projectId === next.id) plans.set(run.plan.id, run.plan)
  }
  publishProject()
  return editorProject(project)
}

async function importMedia() {
  requireActivation('media')
  ensureEditable()
  const projectId = project.id
  const choice = await dialog.showOpenDialog(editor, {
    properties: ['openFile', 'multiSelections'],
    filters: [{ name: 'Media', extensions: ['mp4','mov','mkv','webm','avi','mxf','mts','m4v','mp3','wav','m4a','aac','flac','ogg','aif','aiff','png','jpg','jpeg','webp','bmp','tif','tiff'] }]
  })
  if (choice.canceled) return []
  requireActivation('media')
  const imported = await Promise.all(choice.filePaths.map(async input => {
    try {
      const filename = await files.realpath(input)
      return { filename, probe: await media.probe(filename) }
    } catch { return { failed: path.basename(input) } }
  }))
  return serial(async () => {
    requireActivation('media')
    ensureEditable()
    if (project.id !== projectId) throw Error('The active project changed.')
    const next = copy(project)
    const results = []
    for (const item of imported) {
      if (item.failed) { results.push(item); continue }
      const knownAsset = next.assets.find(a => a.path === item.filename)
      if (knownAsset) { results.push({ id: knownAsset.id }); continue }
      const asset = { ...item.probe, id: randomUUID(), name: path.basename(item.filename), path: item.filename }
      next.assets.push(asset)
      results.push({ id: asset.id })
    }
    if (next.assets.length !== project.assets.length) await update(next)
    return results
  })
}

async function libraryAudioAsset(record, english) {
  const metadata = record.media ?? await media.probe(record.path)
  if (metadata.kind !== 'audio') throw Error('The library file is not playable audio.')
  return { ...metadata, id:randomUUID(), path:record.path,
    name:(!english && record.item.titleZh) || record.item.title, audioLibrary:audioCredit(record.item) }
}

function addLibraryAudio(target, asset) {
  const known = target.assets.find(existing => existing.path === asset.path)
  if (known) return {asset:known, added:false}
  target.assets.push(asset)
  return {asset, added:true}
}

async function acquireLibraryAudio({ ids, addToProject }) {
  requireActivation('media')
  if (!Array.isArray(ids) || !ids.length || ids.length > 120 || ids.some(id => typeof id !== 'string' || id.length > 160)) {
    throw Error('Select up to 120 audio items.')
  }
  if (addToProject) ensureEditable()
  const activeId = project?.id
  const english = settings.language === 'en'
  const acquired = await Promise.all([...new Set(ids)].map(async id => {
    try {
      const record = await audioLibrary.download(id)
      return { id, ...(addToProject && { asset:await libraryAudioAsset(record,english) }) }
    } catch (error) { return { id, failed:error.message } }
  }))
  let added = 0
  let importError
  if (addToProject && acquired.some(item => item.asset)) {
    try {
      await serial(async () => {
        requireActivation('media')
        ensureEditable()
        if (project.id !== activeId) throw Error(english ? 'The project was switched. Audio remains in Downloads.' : '工程已切换，下载的音频仍可在「已下载」中找到。')
        const next = copy(project)
        for (const item of acquired) if (item.asset && addLibraryAudio(next,item.asset).added) added++
        if (added) await update(next)
      })
    } catch (error) { added = 0; importError = error.message }
  }
  return { results:acquired.map(({id,failed}) => ({id,failed})), added, importError }
}

function stopLibraryPreview() {
  audioPreviewSequence++
  if (audioPreviewHandle) handles.delete(audioPreviewHandle)
  audioPreviewHandle = undefined
}

async function previewLibraryAudio({ id }) {
  requireActivation('media')
  ensureProject()
  stopLibraryPreview()
  const sequence = audioPreviewSequence
  const record = await audioLibrary.preview(id)
  const playable = await media.preview(record.path,record.media)
  if (sequence !== audioPreviewSequence) return null
  const url = tokenFor(playable.path)
  audioPreviewHandle = url.split('/').at(-1)
  return {url}
}

async function useLibraryAudioCredit({ id, action, assetId }) {
  requireActivation('media')
  const credit = assetId ? projectAudioCredit(project?.assets.find(asset => asset.id === assetId)?.audioLibrary)
    : audioCredit(await audioLibrary.find(id))
  if (!credit) throw Error('Attribution is unavailable for this item.')
  if (action === 'source') return shell.openExternal(credit.sourceURL)
  clipboard.writeText(attributionText(credit))
}

async function relink(assetId) {
  requireActivation('media')
  ensureEditable()
  const projectId = project.id
  if (!project.assets.some(a => a.id === assetId)) throw Error('Media not found.')
  const file = await dialog.showOpenDialog(editor, { properties: ['openFile'] })
  if (file.canceled) return
  requireActivation('media')
  const filename = await files.realpath(file.filePaths[0])
  const probe = await media.probe(filename)
  return serial(async () => {
    requireActivation('media')
    ensureEditable()
    if (project.id !== projectId) throw Error('The active project changed.')
    const next = copy(project)
    const asset = next.assets.find(a => a.id === assetId)
    if (!asset || asset.kind !== probe.kind) throw Error('The replacement must have the same media type.')
    if (asset.kind !== 'image' && next.clips.some(c => c.assetId === assetId &&
      (c.sourceStart || 0) + sourceLength(c) > probe.duration + 1 / next.fps)) {
      throw Error('The replacement is shorter than the current cuts.')
    }
    Object.assign(asset, probe, { path: filename, name: path.basename(filename) })
    for (const key of previews.keys()) {
      if (!key.startsWith(asset.id + '|')) continue
      const handle = assetPaths.get(key)
      if (handle) handles.delete(handle)
      assetPaths.delete(key)
      previews.delete(key)
    }
    await update(next)
  })
}

function tokenFor(filename) {
  requireActivation('media')
  const token = randomUUID()
  handles.set(token, filename)
  return 'movie-media://asset/' + token
}

function coverURL(id, filename) {
  const old = coverHandles.get(id)
  if (old) {
    coverHandles.delete(id)
    if (old.filename === filename) {
      coverHandles.set(id, old)
      return old.url
    }
    handles.delete(old.url.split('/').at(-1))
  }
  const url = tokenFor(filename)
  coverHandles.set(id, {filename,url})
  if (coverHandles.size > 96) {
    const [first, entry] = coverHandles.entries().next().value
    coverHandles.delete(first)
    handles.delete(entry.url.split('/').at(-1))
  }
  return url
}

async function projectCover({ id }) {
  requireActivation('projects')
  requireActivation('media')
  const value = project?.id === id ? project : await library.open(id)
  const custom = library.coverFile(value)
  if (custom && (await files.stat(custom).catch(() => null))?.isFile()) return coverURL(id, custom)
  for (const asset of value.assets) {
    requireActivation('media')
    if (asset?.kind !== 'video' || typeof asset.path !== 'string') continue
    try {
      const preview = await media.projectCover(asset.path)
      return coverURL(id, preview.path)
    } catch { /* A missing or unreadable video must not mask the next playable asset. */ }
  }
  return null
}

function changeProjectSummary(id, change) {
  return serial(async () => {
    requireActivation('projects')
    if (editBatch?.plan && project?.id === id) throw Error('Wait for the editing batch to finish.')
    const stored = project?.id === id ? project : await library.open(id)
    const next = await change(stored)
    if (project?.id === id && next !== stored) {
      project = next
      publishProject()
    }
    return next !== stored
  })
}

function renameProject({ id, name }) {
  const title = textValue(name, 120)
  if (!title) throw Error('Enter a project name.')
  return changeProjectSummary(id, stored => stored.title === title ? stored
    : library.save({ ...stored, title, updatedAt:Date.now() }))
}

async function pickProjectCover({ id }) {
  requireActivation('projects')
  requireActivation('media')
  const choice = await dialog.showOpenDialog(editor, {
    title:settings.language === 'zh' ? '设置项目封面' : 'Set Project Cover',
    properties:['openFile'], filters:[{name:'Images',extensions:['png','jpg','jpeg','webp','bmp','tif','tiff','heic','avif']}]
  })
  if (choice.canceled) return false
  requireActivation('media')
  const filename = await files.realpath(choice.filePaths[0])
  const cover = await media.projectCover(filename, {imageOnly:true})
  const bytes = await files.readFile(cover.path)
  return changeProjectSummary(id, stored => library.storeCover(stored, bytes))
}

function resetProjectCover({ id }) {
  return changeProjectSummary(id, async stored => {
    if (!stored.coverId) return stored
    const { coverId, ...rest } = stored
    const next = await library.save({ ...rest, updatedAt:Date.now() })
    await library.removeCoverFile(stored)
    return next
  })
}

async function deleteProject({ id }) {
  const getCandidate = () => {
    requireActivation('projects')
    if (project?.id === id && editBatch) throw Error('Wait for the editing batch to finish.')
    return library.deletionCandidate(id)
  }
  const candidate = await serial(getCandidate)
  const english = settings.language === 'en'
  const { response } = await dialog.showMessageBox(editor, {
    type:'warning',
    title:english ? 'Delete Project' : '删除项目',
    message:english ? 'Delete “' + candidate.title + '”?' : '删除项目“' + candidate.title + '”？',
    detail:english
      ? 'The project file will be moved to the Recycle Bin. Original media and exported files will be kept.'
      : '仅将工程文件移入回收站。原始素材和已导出的文件会保留。',
    buttons:english ? ['Cancel','Delete Project'] : ['取消','删除项目'],
    defaultId:0, cancelId:0, noLink:true
  })
  if (response !== 1) return false
  return serial(async () => {
    const current = await getCandidate()
    if (current.identity !== candidate.identity || current.file !== candidate.file) {
      throw Error(english ? 'The project changed. Reopen the project menu and try again.' : '项目已变更，请从项目菜单重新操作。')
    }
    await shell.trashItem(current.file)
    if (project?.id === id) await openProject(undefined)
    else {
      const cover = coverHandles.get(id)
      if (cover) handles.delete(cover.url.split('/').at(-1))
      coverHandles.delete(id)
    }
    return true
  })
}

async function previewMedia({assetId,clipId}) {
  requireActivation('media')
  ensureProject()
  const activeId = project.id
  const view = draftView || project
  const clip = clipId && view.clips.find(item => item.id === clipId && item.assetId === assetId)
  const grade = clip?.grade
  const asset = view.assets.find(a => a.id === assetId)
  if (!asset) throw Error('Media not found.')
  const reverse = clip?.reversed ? reverseWindow(clip, transitions(view), asset.duration) : null
  if (clip?.reversed && !reverse) throw Error('The reversed clip lies outside the source media.')
  const audioOnly = Boolean(reverse && clip.kind === 'audio')
  const cache = assetId+'|'+JSON.stringify([grade || null, reverse, audioOnly])
  if (!previews.has(cache)) previews.set(cache, (async () => {
    try {
      const result = await media.preview(asset.path, asset, { grade, luts:view.luts, reverse, audioOnly })
      if (project?.id !== activeId || project.assets.find(a => a.id === assetId)?.path !== asset.path) {
        throw Error('The active media changed.')
      }
      const url = tokenFor(result.path)
      assetPaths.set(cache, url.split('/').at(-1))
      return { url, origin:result.origin || 0 }
    } catch (error) {
      if (project?.id === activeId && project.assets.find(a => a.id === assetId)?.path === asset.path) previews.delete(cache)
      throw error
    }
  })())
  return previews.get(cache)
}

function previewColor({clipId}) {
  requireActivation('media')
  ensureProject()
  const view = draftView || project
  const clip = view.clips.find(item => item.id === clipId && ['title','solid'].includes(item.kind))
  if (!clip) throw Error('Clip not found.')
  return applyColor(clip.grade, view.luts, clip.color || (clip.kind === 'title' ? '#ffffff' : '#263443'))
}

async function serveMedia(request) {
  if (!activation.permits('media')) return new Response(null, { status:403 })
  const uri = new URL(request.url)
  const file = uri.hostname === 'asset' && handles.get(uri.pathname.slice(1))
  const info = file && await files.stat(file).catch(() => null)
  if (!activation.permits('media')) return new Response(null, { status:403 })
  if (!info?.isFile()) return new Response(null, { status: 404 })
  const types = { '.mp4': 'video/mp4', '.m4v': 'video/mp4', '.mov': 'video/quicktime', '.webm': 'video/webm',
    '.m4a': 'audio/mp4', '.mp3': 'audio/mpeg', '.wav': 'audio/wav', '.ogg': 'audio/ogg', '.flac': 'audio/flac',
    '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png', '.webp': 'image/webp', '.gif': 'image/gif', '.bmp': 'image/bmp' }
  const headers = { 'Content-Type': types[path.extname(file).toLowerCase()] || 'application/octet-stream', 'Accept-Ranges': 'bytes' }
  const range = request.headers.get('range')
  const parts = /^bytes=(\d*)-(\d*)$/.exec(range || '')
  let start = 0
  let stop = info.size - 1
  if (range) {
    if (parts && (parts[1] || parts[2])) {
      if (parts[1]) {
        start = Number(parts[1])
        if (parts[2]) stop = Math.min(stop, Number(parts[2]))
      } else {
        start = Math.max(0, info.size - Number(parts[2]))
      }
    } else {
      start = NaN
    }
    if (!Number.isSafeInteger(start) || start > stop || !Number.isSafeInteger(stop)) {
      return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + info.size } })
    }
    headers['Content-Range'] = 'bytes ' + start + '-' + stop + '/' + info.size
  }
  headers['Content-Length'] = String(Math.max(0, stop - start + 1))
  const body = request.method === 'HEAD' || !info.size ? null : Readable.toWeb(fs.createReadStream(file, { start, end: stop }))
  return new Response(body, { status: range ? 206 : 200, headers })
}

async function actualExport(snapshot, output, job) {
  job.signal.throwIfAborted()
  requireActivation('export')
  renderTask = job
  const { signal } = job
  send('movie:exportProgress', { phase: 'running', progress: 0 })
  try {
    const result = await media.render(snapshot, output, {
      signal, onProgress: progress => send('movie:exportProgress', { phase: 'running', progress })
    })
    send('movie:exportProgress', { phase: 'finished', path: output })
    return { ...result, path: output }
  } catch (error) {
    send('movie:exportProgress', signal.aborted ? { phase:'cancelled' } : { phase:'failed', message:error.message })
    throw error
  } finally {
    renderTask = undefined
  }
}

function enqueueExport(snapshot, output, owner) {
  requireActivation('export')
  if (quitApproved) throw new DOMException('AIYOUMOVIE is closing.', 'AbortError')
  const control = new AbortController()
  const signal = owner ? AbortSignal.any([control.signal, owner.signal]) : control.signal
  signal.throwIfAborted()
  const job = { control, signal }
  let cancelWaiting
  const waiting = new Promise((_, reject) => {
    cancelWaiting = () => reject(signal.reason)
    signal.addEventListener('abort', cancelWaiting, { once:true })
  })
  const work = exportTail.then(() => {
    signal.removeEventListener('abort', cancelWaiting)
    return actualExport(snapshot, output, job)
  })
  exportTail = work.catch(() => {})
  job.work = Promise.race([work, waiting]).finally(() => exportJobs.delete(job))
  exportJobs.add(job)
  return job.work
}

async function exportInDialog() {
  ensureEditable('export')
  if (!duration(project)) throw Error('Add clips before exporting.')
  const projectId = project.id
  const filename = await dialog.showSaveDialog(editor, {
    title: settings.language === 'zh' ? '导出成片' : 'Export video',
    defaultPath: (project.title.replace(/[<>:"/\\|?*]/g, '_') || 'AIYOUMOVIE') + '.mp4',
    filters: [{ name: 'MP4 Video', extensions: ['mp4'] }]
  })
  if (filename.canceled) return
  const snapshot = await serial(() => {
    ensureEditable('export')
    if (project.id !== projectId) throw Error('The active project changed.')
    if (!duration(project)) throw Error('Add clips before exporting.')
    return copy(project)
  })
  try { return await enqueueExport(snapshot, filename.filePath) }
  catch (error) { if (error.name !== 'AbortError') throw error }
}

async function exportPlan(snapshot, name, owner) {
  requireActivation('export')
  await files.mkdir(exportDir(), { recursive: true })
  owner.signal.throwIfAborted()
  const base = textValue(name, 120).replace(/\.mp4$/i, '').replace(/[^\p{L}\p{N} _-]/gu, '_').replace(/[ .]+$/, '') || 'AIYOUMOVIE'
  const pathname = path.join(exportDir(), base + '-' + randomUUID().slice(0, 8) + '.mp4')
  return enqueueExport(snapshot, pathname, owner)
}

function planDescription(method, clip, projectCopy, removed = false) {
  const lane = projectCopy.tracks.find(t => t.id === clip?.trackId)?.name
  const translated = {
    add_clip: ['放入素材', 'Place media'], add_title: ['放入标题', 'Place title'], add_solid: ['放入色块', 'Place solid'],
    split_clip: ['切割', 'Split'], move_clip: ['移动', 'Move'], trim_clip: ['修剪', 'Trim'],
    delete_clips: ['移除或补齐间隙', 'Delete or close gap'], set_captions: ['放入字幕', 'Place subtitle'],
    set_audio: ['调节音频', 'Adjust audio'], set_track: ['调整轨道', 'Adjust track'],
    import_lut: ['导入 LUT','Import LUT'], set_grade: ['调整色彩','Color grade'],
    set_speed: ['调整速度','Set speed'], set_speed_ramp: ['设置变速曲线','Set speed ramp'],
    set_transition: ['配置转场','Set transition'],
    add_track: ['添加轨道', 'Add track'], set_sequence: ['调整画面规格', 'Adjust sequence']
  }
  const words = removed ? ['移除片段','Remove clip'] : (translated[method] ?? ['剪辑','Edit'])
  const label = words[settings.language === 'en' ? 1 : 0]
  return clip ? label + ' · ' + [lane, clip.start.toFixed(2) + 's', clip.text?.slice(0, 36)].filter(Boolean).join(' · ') : label
}

function editsBetween(before, after, method) {
  const audioImport = method === 'import_audio_asset' && before.assets.length !== after.assets.length
  const gradeImport = (before.luts?.length || 0) !== (after.luts?.length || 0)
  const structural = ['set_sequence','set_track','add_track'].includes(method) || gradeImport || audioImport ||
    JSON.stringify(before.captionStyle) !== JSON.stringify(after.captionStyle) ||
    before.tracks.find(t => t.kind==='caption')?.hidden !== after.tracks.find(t => t.kind==='caption')?.hidden
  const steps = []
  if (structural) {
    const label = audioImport
      ? (settings.language === 'zh' ? '导入音频' : 'Import audio') + ' · ' + after.assets.at(-1).name
      : planDescription(gradeImport ? 'import_lut' : method,null,after)
    steps.push({ method, barrier:true, label, structure:{
      tracks:after.tracks, width:after.width, height:after.height, fps:after.fps, luts:after.luts, captionStyle:after.captionStyle,
      ...(audioImport && { assets:after.assets }) } })
  }
  const old = new Map(before.clips.map(c => [c.id, c]))
  const now = new Map(after.clips.map(c => [c.id, c]))
  return steps.concat([...new Set([...old.keys(), ...now.keys()])].flatMap(clipId => {
    const previous = old.get(clipId)
    const clip = now.get(clipId)
    if (JSON.stringify(previous) === JSON.stringify(clip)) return []
    const target = clip || previous
    return [{ method, clip, previous, id: clipId, trackId: target.trackId, time: target.start,
      assetId: target.assetId, kind: target.kind, key: target.linkId || clipId,
      label: planDescription(method, target, after, !clip) }]
  }))
}

async function recognize(asset, options = {}) {
  requireActivation('media')
  const controller = new AbortController()
  const signal = options.signal ? AbortSignal.any([controller.signal, options.signal]) : controller.signal
  speechTasks.add(controller)
  send('movie:speechProgress',{ active:true, name:asset.name, progress:0 })
  try {
    return await transcription(asset,{
      language:options.language || settings.speechLanguage, words:options.words === true, signal,
      onModelProgress:progress => send('movie:speechProgress',{active:true,name:asset.name,phase:'model',progress}),
      onProgress:progress => send('movie:speechProgress',{active:true,name:asset.name,progress})
    })
  } finally {
    speechTasks.delete(controller)
    if (!speechTasks.size) send('movie:speechProgress',{active:false})
  }
}

function wordsInSegments(result) {
  const words = (result.words || []).slice().sort((a,b) => a.start-b.start)
  let cursor = 0
  return result.segments.map(segment => {
    while (cursor < words.length && words[cursor].end <= segment.start) cursor++
    const inSentence = []
    while (cursor < words.length && words[cursor].start < segment.end) inSentence.push(words[cursor++])
    return { ...segment, words:inSentence }
  })
}

function autoCaptions(args) {
  return !args.remove && !args.cues && (Array.isArray(args.clip_ids) ||
    !['edit','position','size','highlight','hidden'].some(key => Object.hasOwn(args,key)))
}

async function prepareCaptions(snapshot, args, signal) {
  const sources = speechTargets(snapshot, args.clip_ids)
  if (!sources.length) throw Error('No speech-capable timeline media was selected.')
  const assets = new Map(sources.map(({ asset }) => [asset.id, asset]))
  const transcripts = new Map(await Promise.all([...assets].map(async ([id, asset]) =>
    [id, wordsInSegments(await recognize(asset, { language:args.language, words:true, signal }))])))
  const ready = sources.map(({ clip, asset }) => ({ clipId:clip.id, segments:transcripts.get(asset.id) }))
  if (!ready.some(item => item.segments.length)) throw Error('No speech was detected in the selected media.')
  return { ...args, transcripts:ready }
}

async function applyEdit(next, method, args) {
  requireActivation('editing')
  // Automatically generated cues are added only from a prepared, still-current recognition job.
  if (method === 'set_captions' && autoCaptions(args) && !Array.isArray(args.transcripts)) {
    throw Error('Generate the captions before applying them.')
  }
  if (method === 'import_lut' || method === 'set_grade' && typeof args.look === 'string' && /\.cube$/i.test(args.look)) {
    const filename = method === 'import_lut' ? args.path : args.look
    if (typeof filename !== 'string' || !path.isAbsolute(filename) || !/\.cube$/i.test(filename) ||
        /^\\\\/.test(filename)) throw Error('Choose an absolute local .cube file.')
    const info = await files.stat(filename)
    if (!info.isFile() || info.size > 9 * 1024 * 1024) throw Error('Choose a valid local .cube LUT under 9 MB.')
    const imported = manageTimeline(next,'import_lut',{filename,cubeText:await files.readFile(filename,'utf8')})
    if (method === 'import_lut') return imported
    args = { ...args, look:imported.look }
  }
  return manageTimeline(next,method,args)
}

async function transcriptForProject(projectId, args) {
  ensureProject()
  if (projectId !== project?.id) throw Error('The active project changed.')
  const draft = args.plan_id && plans.get(args.plan_id)?.draft
  if (args.plan_id && !draft) throw Error('Draft not found.')
  const asset = (draft || project).assets.find(item => item.id === args.asset_id)
  if (!asset) throw Error('Media not found.')
  const result = await recognize(asset,args)
  if (projectId !== project?.id) throw Error('The active project changed.')
  const start = args.start ?? 0
  const stop = args.end ?? Infinity
  if (start < 0 || stop <= start) throw Error('Choose an end after the start.')
  const windowed = list => list.filter(segment => segment.end > start && segment.start < stop)
  const segments = windowed(result.segments)
  const words = result.words && windowed(result.words)
  return { ...result, segments:segments.slice(0,450), words:words?.slice(0,1200),
    truncated:segments.length > 450 || words?.length > 1200 || false }
}

async function runMCP(projectId, method, args, provider) {
  requireActivation('agent')
  if (provider !== settings.agentProvider) throw Error('The editing provider changed.')
  const requestedPlan = plans.get(args.plan_id)
  if (requestedPlan && (requestedPlan.provider || 'dsh') !== provider) throw Error('Plan not found.')
  if (method === 'get_transcript') return transcriptForProject(projectId,args)
  if (method === 'set_captions' && autoCaptions(args)) return transcribePlanCaptions(projectId, args)
  if (method === 'import_audio_asset') return importPlanAudio(projectId,args)
  if (method === 'search_audio_library') {
    requireActivation('media')
    ensureProject()
    if (projectId !== project.id) throw Error('This editor is no longer on the same project.')
    const result = await audioLibrary.search({ ...args, limit:Math.min(30,args.limit ?? 18) })
    if (projectId !== project?.id) throw Error('This editor is no longer on the same project.')
    return { ...result, items:result.items.map(({id,...item}) => ({ audio_id:id,...item })) }
  }
  return serial(async () => {
    requireActivation('agent')
    ensureProject()
    if (provider !== settings.agentProvider || projectId !== project.id) throw Error('This editing session is no longer active.')
    const plan = plans.get(args.plan_id)
    const draft = plan?.draft
    switch (method) {
      case 'movie/plan_bound': {
        if (provider !== 'dsh') return {}
        const bound = plans.get(args.plan_id)
        if (bound && !bound.session) {
          bound.session = args.session_id
          bound.turn = args.turn
          publishCards()
        }
        return {}
      }
      case 'movie/turn_ended':
        if (provider !== 'dsh') return {}
        for (const p of plans.values()) {
          if (p.provider === provider && p.phase === 'planning' && args.plan_ids.includes(p.id)) {
            p.captionControl?.abort()
            p.audioControl?.abort()
            p.phase = 'interrupted'
            p.message = settings.language === 'zh' ? '本轮还没有提交计划，草案已保留。' : 'The turn ended before its plan was submitted. The draft was kept.'
          }
        }
        publishCards()
        return {}
      case 'get_project':
        if (args.plan_id && !draft) throw Error('The draft is unavailable.')
        return describeProject(draft || project)
      case 'list_media':
        requireActivation('media')
        if (args.plan_id && !draft) throw Error('The draft is unavailable.')
        return { assets: (draft || project).assets.map(a => ({ asset_id:a.id, name:a.name, kind:a.kind, duration:a.duration,
          width:a.width,height:a.height,fps:a.fps,has_audio:a.hasAudio,...(a.audioLibrary && {audio_library:a.audioLibrary}) })) }
      case 'list_looks':
        requireActivation('editing')
        if (args.plan_id && !draft) throw Error('Draft not found.')
        return { looks:listLooks(draft || project) }
      case 'begin_edit_plan': {
        ensureEditable()
        const goal = textValue(args.goal, 300)
        if (!goal) throw Error('Provide an editing goal.')
        if (plans.size >= 48) {
          const old = [...plans.values()].find(p => terminal(p))
          if (!old) throw Error('Discard an unused draft before opening another.')
          plans.delete(old.id)
        }
        const id = randomUUID().replaceAll('-', '')
        plans.set(id, { id, goal, provider, phase: 'planning', steps: [], tasks: [], exports: [], draft: copy(project), revision: project.revision })
        if (provider === 'opencode') publishCards()
        return { plan_id: id, state: 'planning', steps: 0 }
      }
      case 'get_edit_plan_status':
        if (!plan) throw Error('Plan not found.')
        return { plan_id: plan.id, state: plan.phase, steps: plan.steps.length, result: plan.result }
      case 'resume_edit_plan':
        if (plan?.phase !== 'interrupted' || !plan.resume || plan.revision !== project.revision) throw Error('Use the Resume action in the existing plan card.')
        plan.phase = 'planning'
        plan.resume = false
        plan.message = undefined
        publishCards()
        return { plan_id: plan.id, state: plan.phase, steps: plan.steps.length }
      case 'discard_edit_plan':
        if (!plan || terminal(plan) || plan.phase === 'executing') throw Error('The draft cannot be discarded.')
        plan.captionControl?.abort()
        plan.audioControl?.abort()
        plans.delete(plan.id)
        publishCards()
        return { state: 'cancelled' }
      case 'submit_edit_plan':
        if (plan?.phase !== 'planning' || !plan.steps.length) throw Error('Stage at least one edit before submitting.')
        if (plan.captionControl) throw Error('Wait for speech recognition before submitting this plan.')
        if (plan.audioControl) throw Error('Wait for the audio download before submitting this plan.')
        if (plan.revision !== project.revision) throw Error('The timeline changed. Create a fresh plan.')
        plan.phase = 'awaiting_confirmation'
        publishCards()
        return { plan_id: plan.id, state: plan.phase, steps: plan.steps.length }
      default: {
        if (plan?.phase !== 'planning') throw Error('Use begin_edit_plan and include its plan_id.')
        if (plan.tasks.length >= 2000) throw Error('The plan is too large.')
        if (method === 'export') {
          requireActivation('export')
          const name = textValue(args.name, 120)
          if (!duration(plan.draft)) throw Error('Add clips before scheduling export.')
          if (plan.exports.length >= 4) throw Error('The plan can contain up to four exports.')
          plan.exports.push(name)
          plan.steps.push((settings.language === 'zh' ? '导出' : 'Export') + (name ? ' · ' + name : ''))
          publishCards()
          return { state: 'planned_output', plan_id: plan.id }
        }
        return stageEdit(plan, method, args)
      }
    }
  })
}

async function stageEdit(plan, method, args) {
  const next = copy(plan.draft)
  const result = await applyEdit(next, method, args)
  return recordPlanEdit(plan,method,next,result)
}

function recordPlanEdit(plan, method, next, result) {
  const tasks = editsBetween(plan.draft,next,method)
  if (plan.tasks.length + tasks.length > 2000) throw Error('The plan is too large.')
  plan.draft = next
  plan.tasks.push(...tasks)
  plan.steps.push(...tasks.map(task => task.label))
  publishCards()
  return { ...result, plan_id:plan.id, state:'draft', steps:plan.steps.length }
}

async function importPlanAudio(projectId, args) {
  requireActivation('media')
  requireActivation('editing')
  const {plan,draft,base,control,english} = await serial(() => {
    ensureEditable()
    if (projectId !== project.id) throw Error('This editor is no longer on the same project.')
    const plan = plans.get(args.plan_id)
    if (plan?.phase !== 'planning') throw Error('Use begin_edit_plan and include its plan_id.')
    if (plan.revision !== project.revision) throw Error('The timeline changed. Create a fresh plan.')
    if (plan.audioControl) throw Error('An audio item is already being prepared for this plan.')
    plan.audioControl = new AbortController()
    return {plan,draft:plan.draft,base:project,control:plan.audioControl,english:settings.language === 'en'}
  })
  try {
    const record = await audioLibrary.download(args.audio_id)
    control.signal.throwIfAborted()
    const prepared = await libraryAudioAsset(record,english)
    return await serial(() => {
      control.signal.throwIfAborted()
      ensureEditable()
      if (project !== base || plans.get(plan.id) !== plan || plan.phase !== 'planning' || plan.draft !== draft) {
        throw Error('The project or draft changed while preparing the audio. Try again in the current draft.')
      }
      const next = copy(draft)
      const {asset} = addLibraryAudio(next,prepared)
      return recordPlanEdit(plan,'import_audio_asset',next,{
        audio_id:record.item.id, asset_id:asset.id, name:asset.name,duration:asset.duration,
        license:record.item.license,attribution:attributionText(prepared.audioLibrary)
      })
    })
  } finally {
    delete plan.audioControl
    control.abort()
  }
}

async function transcribePlanCaptions(projectId, args) {
  requireActivation('media')
  requireActivation('editing')
  const context = await serial(() => {
    ensureEditable()
    if (projectId !== project.id) throw Error('This editor is no longer on the same project.')
    const plan = plans.get(args.plan_id)
    if (plan?.phase !== 'planning') throw Error('Use begin_edit_plan and include its plan_id.')
    if (plan.captionControl) throw Error('Speech recognition is already running for this plan.')
    if (plan.revision !== project.revision) throw Error('The timeline changed. Create a fresh plan.')
    plan.captionControl = new AbortController()
    return { plan, draft:plan.draft, base:project, control:plan.captionControl }
  })
  const { plan, draft, base, control } = context
  try {
    const prepared = await prepareCaptions(draft, args, control.signal)
    return await serial(() => {
      control.signal.throwIfAborted()
      ensureEditable()
      if (project !== base || plans.get(plan.id) !== plan || plan.phase !== 'planning' || plan.draft !== draft) {
        throw Error('The project or draft changed during speech recognition. Generate captions again.')
      }
      return stageEdit(plan, 'set_captions', prepared)
    })
  } finally {
    delete plan.captionControl
    control.abort()
  }
}

function schedule(tasks, concurrency) {
  const last = new Map()
  let barrier = -1
  return tasks.map((task, index) => {
    const resource = task.key ?? 'structure'
    const needs = new Set()
    if (barrier >= 0) needs.add(barrier)
    if (last.has(resource)) needs.add(last.get(resource))
    if (task.barrier) {
      for (const previous of last.values()) needs.add(previous)
      last.clear()
      barrier = index
    }
    last.set(resource, index)
    return { ...task, index, needs: [...needs], concurrency }
  })
}

function stageTask(target, task) {
  if (task.barrier) {
    Object.assign(target, copy(task.structure))
  } else {
    const index = target.clips.findIndex(c => c.id === task.id)
    if (index < 0 && task.clip) target.clips.push(copy(task.clip))
    if (index >= 0 && task.clip) target.clips[index] = copy(task.clip)
    if (index >= 0 && !task.clip) target.clips.splice(index, 1)
  }
}

function releaseTimeline(run) {
  if (editBatch !== run) return
  draftView = undefined
  editBatch = undefined
  send('movie:execution', false)
  publishProject()
}

async function executePlan(run) {
  const { plan, control, projectId } = run
  const executionSettings = { ...settings }
  editBatch = run
  draftView = copy(project)
  plan.phase = 'executing'
  plan.progress = { completed: 0, total: plan.tasks.length + plan.exports.length, activities: [] }
  const active = new Map()
  const complete = new Set()
  const tasks = schedule(plan.tasks, executionSettings.workers)
  const todo = [...tasks]
  const available = Array.from({ length: executionSettings.workers }, (_, i) => i)
  const running = new Set()
  let failure
  let committed = false
  const outputs = []
  const emitProgress = () => {
    plan.progress.activities = [...active.values()].map(t => t.label)
    publishCards()
  }
  const runTask = async (task, worker) => {
    active.set(worker, task)
    emitProgress()
    const wait = (task.kind === 'caption' ? 850 : task.method === 'add_clip' ? 1040 : 900) / executionSettings.speed
    const gesture = { id:task.id, method:task.method, kind:task.kind, assetId:task.assetId,
      trackId:task.trackId, time:task.time, label:task.label, worker, style:executionSettings.cursor, duration:wait }
    send('movie:gesture',{...gesture,phase:'begin'})
    await pause(Math.round(wait * .78), undefined, { signal: control.signal })
    requireActivation('agent')
    requireActivation('editing')
    stageTask(draftView, task)
    publishProject(false)
    send('movie:gesture',{...gesture,phase:'land'})
    await pause(Math.round(wait * .22), undefined, { signal: control.signal })
    complete.add(task.index)
    plan.progress.completed += 1
  }
  try {
    requireActivation('agent')
    if (plan.tasks.length) requireActivation('editing')
    if (plan.exports.length) requireActivation('export')
    send('movie:execution', true)
    emitProgress()
    while (todo.length || running.size) {
      if (control.signal.aborted) throw (failure || control.signal.reason)
      const nextIndex = todo.findIndex(t => t.needs.every(key => complete.has(key)))
      if (available.length && nextIndex >= 0) {
        const [task] = todo.splice(nextIndex, 1)
        const worker = available.shift()
        const job = runTask(task, worker).catch(error => {
          failure = error
          control.abort(error)
        }).finally(() => {
          available.push(worker)
          active.delete(worker)
          running.delete(job)
          send('movie:gesture', { worker, phase: 'end' })
          emitProgress()
        })
        running.add(job)
      } else {
        if (!running.size) throw Error('The edit steps could not be scheduled.')
        await Promise.race(running)
      }
    }
    const snapshot = await serial(async () => {
      requireActivation('agent')
      if (control.signal.aborted) throw (failure || control.signal.reason)
      if (project?.id !== projectId || project.revision !== plan.revision) throw Error('The timeline changed. Plan again.')
      draftView = undefined
      if (plan.tasks.length) await update(plan.draft)
      committed = plan.tasks.length > 0
      const snapshot = copy(project)
      releaseTimeline(run)
      return snapshot
    })
    for (const name of plan.exports) {
      if (control.signal.aborted) throw control.signal.reason
      outputs.push(await exportPlan(snapshot, name, control))
      plan.progress.completed += 1
      emitProgress()
    }
    plan.phase = 'finished'
    plan.message = (settings.language === 'zh' ? '已完成 ' + plan.steps.length + ' 步' : 'Completed ' + plan.steps.length + ' steps') +
      (outputs.length ? '\n' + outputs.map(output => output.path).join('\n') : '')
    plan.result = { committed, outputs }
  } catch (error) {
    control.abort()
    await Promise.allSettled(running)
    plan.phase = 'failed'
    plan.message = (committed && settings.language === 'zh' ? '剪辑已保存。' : committed ? 'The edit was saved. ' : '') +
      (error?.name === 'AbortError' ? (settings.language === 'zh' ? '已停止。' : 'Stopped.') : (error?.message || 'Editing stopped.'))
    if (outputs.length) plan.message += '\n' + outputs.map(output => output.path).join('\n')
    plan.result = { committed, outputs, error:plan.message }
  } finally {
    plan.draft = undefined
    delete plan.tasks
    delete plan.exports
    releaseTimeline(run)
    publishCards()
    try { await serial(() => archiveCard(projectId, plan), true) } catch { /* Project sits on its own durable save path. */ }
    planRuns.delete(plan.id)
  }
}

function syncDrawer() {
  if (!agentView) return
  const [width, height] = editor.getContentSize()
  const x = Math.min(width, Math.max(0, Math.floor(drawerBounds.x)))
  const y = Math.min(height, Math.max(0, Math.floor(drawerBounds.y)))
  const w = Math.max(0, Math.min(width - x, Math.floor(drawerBounds.width)))
  const h = Math.max(0, Math.min(height - y, Math.floor(drawerBounds.height)))
  agentView.setBounds({ x, y, width: w, height: h })
  agentView.setVisible(drawerVisible && w > 0 && h > 0)
}

function interruptPlanning(provider) {
  for (const plan of plans.values()) {
    if (plan.provider !== provider || plan.phase !== 'planning') continue
    plan.captionControl?.abort()
    plan.audioControl?.abort()
    plan.phase = 'interrupted'
  }
  publishCards()
}

async function clearAgent() {
  agentGeneration += 1
  drawerVisible = false
  const old = agentView
  agentView = undefined
  if (old) {
    editor.contentView.removeChildView(old)
    old.webContents.close()
  }
  startingAgent = undefined
  await workbench?.close()
}

function configureWorkbenchPopups(contents, canOpen) {
  let loginWindow
  const closeLogin = () => { if (loginWindow && !loginWindow.isDestroyed()) loginWindow.destroy() }
  const openExternal = url => { void shell.openExternal(url).catch(() => {}) }
  contents.once('destroyed', closeLogin)
  contents.setWindowOpenHandler(({ url, frameName, postBody }) => {
    if (!canOpen()) return { action: 'deny' }
    // DSH opens a blank tab on the click, then supplies the authorization URL asynchronously.
    if (url === 'about:blank' && (frameName === '' || frameName === '_blank') && !postBody) {
      closeLogin()
      return { action: 'allow', overrideBrowserWindowOptions: { show: false } }
    }
    if (/^https?:\/\//i.test(url) && !/^https?:\/\/(127\.|localhost)/i.test(url)) openExternal(url)
    return { action: 'deny' }
  })
  contents.on('did-create-window', popup => {
    loginWindow = popup
    const close = () => { if (!popup.isDestroyed()) popup.destroy() }
    const timer = setTimeout(close, 600_000)
    timer.unref()
    popup.once('closed', () => {
      clearTimeout(timer)
      if (loginWindow === popup) loginWindow = undefined
    })
    let handled = false
    const intercept = event => {
      if (event.isMainFrame && event.url === 'about:blank') return
      event.preventDefault()
      if (!event.isMainFrame || handled) return
      handled = true
      const url = URL.parse(event.url)
      if (canOpen() && url?.origin === 'https://platform.deepseek.com' && url.pathname === '/dsh/authorize' &&
          !url.username && !url.password && !url.hash) openExternal(url.href)
      setImmediate(close)
    }
    popup.webContents.setWindowOpenHandler(() => ({ action: 'deny' }))
    popup.webContents.on('will-frame-navigate', intercept)
    popup.webContents.on('will-redirect', intercept)
  })
}

async function openAgent() {
  requireActivation('agent')
  ensureProject()
  drawerVisible = true
  const generation = agentGeneration
  const state = await components.dshState()
  if (generation !== agentGeneration || state.phase !== 'ready') return state
  requireActivation('agent')
  if (startingAgent) return startingAgent
  if (agentView) { syncDrawer(); return { phase:'open' } }
  const pending = (async () => {
    const provider = settings.agentProvider
    const location = await workbench.open({ id: project.id, title: project.title }, settings.language, provider)
    if (generation !== agentGeneration) return
    requireActivation('agent')
    const origin = new URL(location).origin
    const view = new WebContentsView({
      webPreferences: {
        ...(provider === 'dsh' && { preload: path.join(appDir, 'workbench-preload.cjs') }),
        contextIsolation: true, nodeIntegration: false, sandbox: true, partition: 'aiyoumovie-workbench-' + randomUUID()
      }
    })
    agentView = view
    editor.contentView.addChildView(view)
    view.setBackgroundColor('#15171b')
    syncDrawer()
    view.webContents.on('will-navigate', (event, url) => {
      if (new URL(url).origin !== origin) event.preventDefault()
    })
    view.webContents.on('will-redirect', (event, url) => {
      if (new URL(url).origin !== origin) event.preventDefault()
    })
    if (provider === 'dsh') {
      const contents = view.webContents
      configureWorkbenchPopups(contents, () => view === agentView && activation.permits('agent') &&
        !contents.isDestroyed() && URL.parse(contents.getURL())?.origin === origin)
    } else view.webContents.setWindowOpenHandler(() => ({ action: 'deny' }))
    view.webContents.on('did-finish-load', publishCards)
    await view.webContents.loadURL(location)
    return { phase:'open' }
  })()
  startingAgent = pending
  try {
    return await pending
  } catch (error) {
    if (generation === agentGeneration) await clearAgent()
    throw error
  } finally {
    if (startingAgent === pending) startingAgent = undefined
  }
}

async function downloadAgent({ repair = false } = {}) {
  requireActivation('agent')
  try {
    if (repair) {
      const projectId = project?.id
      await clearAgent()
      if (project?.id === projectId) drawerVisible = true
    }
    requireActivation('agent')
    await components.installDSH({ repair })
    send('movie:agentSetup', { phase:'ready' })
  } catch (error) {
    if (quitApproved) return
    if (error?.name === 'AbortError') {
      send('movie:agentSetup', { phase:'canceled', runtimeReady:await components.dshReady() })
    } else {
      send('movie:agentSetup', { phase:'failed', message:componentProblem(error, 'dsh') })
    }
  }
}

async function configureAgentModels() {
  const generation = agentGeneration
  const state = await openAgent()
  const view = agentView
  if (generation !== agentGeneration || state?.phase !== 'open' || !view || !workbench.origin ||
      URL.parse(view.webContents.getURL())?.origin !== workbench.origin) return state
  await view.webContents.executeJavaScript(
    "globalThis.__aiyoumovieConfigureModels = true; document.dispatchEvent(new Event('aiyoumovie:configure-models'))"
  )
  return state
}

async function cardAction({ id, session, turn, action }, native = false) {
  requireActivation('agent')
  ensureProject()
  const plan = plans.get(id)
  const matches = native
    ? plan?.provider === 'opencode' && settings.agentProvider === 'opencode'
    : settings.agentProvider === 'dsh' && plan?.provider !== 'opencode' && plan?.session === session && plan?.turn === turn
  if (!plan || !matches || !drawerVisible) {
    return settings.language === 'zh' ? '这项计划已失效。' : 'This plan is no longer active.'
  }
  switch (action) {
    case 'execute':
      if (plan.phase !== 'awaiting_confirmation' || editBatch) {
        return settings.language === 'zh' ? '计划尚未就绪，或有其他计划正在执行。' : 'The plan is still being prepared or another plan is running.'
      }
      if (plan.revision !== project.revision) return settings.language === 'zh' ? '时间轴已修改，请重新规划。' : 'The timeline has changed. Plan again.'
      {
        const run = { plan, projectId:project.id, control:new AbortController() }
        planRuns.set(plan.id, run)
        run.work = executePlan(run)
      }
      return null
    case 'cancel':
      if (plan.phase === 'executing') {
        planRuns.get(id)?.control.abort()
      } else if (!terminal(plan) && plan.phase !== 'executing') {
        plan.captionControl?.abort()
        plan.audioControl?.abort()
        plans.delete(id)
        publishCards()
      }
      return null
    case 'resume':
      if (plan.phase !== 'interrupted') return 'This plan cannot be resumed.'
      require('electron').clipboard.writeText(settings.language === 'zh'
        ? '请用 resume_edit_plan 续排并提交此草案，其 plan_id 为 ' + plan.id
        : 'Resume this draft with resume_edit_plan and submit it for review. The plan_id is ' + plan.id)
      plan.resume = true
      return settings.language === 'zh' ? '已复制续排指令。' : 'Resume prompt copied.'
    default:
      return 'Unknown plan action.'
  }
}

async function saveSettings(args) {
  settings = {
    language: ['zh','en'].includes(args.language) ? args.language : settings.language,
    speechLanguage:['auto','zh','en'].includes(args.speechLanguage) ? args.speechLanguage : settings.speechLanguage,
    workers: Number.isSafeInteger(args.workers) && args.workers >= 1 && args.workers <= 16 ? args.workers : settings.workers,
    speed: [1, 1.5, 2, 5].includes(args.speed) ? args.speed : settings.speed,
    cursor: ['arrow','compact','crosshair'].includes(args.cursor) ? args.cursor : settings.cursor,
    follow: typeof args.follow === 'boolean' ? args.follow : settings.follow,
    agentProvider: settings.agentProvider
  }
  await atomicWrite(preferencesFile, settings)
  workbench.setLanguage(settings.language)
  publishCards()
  return settings
}

const settingErrors = {
  KEY_INVALID: ['请输入有效的 DeepSeek API Key。', 'Enter a valid DeepSeek API key.'],
  KEY_STORAGE_FAILED: ['无法访问 Windows 凭据存储。', 'Could not access Windows credential storage.'],
  SKILLS_FAILED: ['无法更新默认剪辑 Skills，请稍后重试。', 'Could not update default editing Skills. Try again later.'],
  SKILLS_CANCELED: ['已取消下载 Skills。', 'Skills download canceled.'],
  SETTINGS_EDITING: ['请等待当前剪辑执行完成。', 'Wait for the current edit to finish.'],
  UPDATE_BUSY: ['正在下载更新，请稍候。', 'An update is downloading.'],
  UPDATE_MISSING: ['请先重新检查更新。', 'Check for updates again first.'],
  UPDATE_OFFLINE: ['无法连接版本更新服务。', 'Could not reach the update service.'],
  UPDATE_INVALID: ['更新校验失败，请重新检查更新。', 'Update verification failed. Check for updates again.'],
  UPDATE_DOWNLOAD_FAILED: ['下载安装包失败，请重试。', 'Could not download the installer. Try again.'],
  UPDATE_OPEN_FAILED: ['无法启动安装程序，请重试。', 'Could not open the installer. Try again.'],
  UPDATE_CANCELED: ['已取消下载更新。', 'Update download canceled.'],
  UPDATE_UNAVAILABLE: ['此平台暂不支持应用内更新。', 'In-app updates are unavailable on this platform.']
}

function settingError(code) {
  return Error(settingErrors[code][settings.language === 'en' ? 1 : 0])
}

function settingFailure(error, fallback) {
  throw settingError(Object.hasOwn(settingErrors, error?.code) ? error.code : fallback)
}

async function getSettingsInfo() {
  const canUseAgent = activation.permits('agent')
  const [keyStatus, dshStatus] = canUseAgent
    ? await Promise.all([deepSeekKey.status(), components.dshState()]) : ['unavailable', { phase:'unavailable' }]
  return {
    accountLabel:activation.snapshot().accountLabel || '',
    version:app.getVersion(),
    keyStatus,
    dshStatus,
    agentConnected:canUseAgent && !!agentView && !!workbench.origin,
    canUpdate:!!appUpdater
  }
}

async function refreshSettingsWorkbench() {
  if (!agentView && !startingAgent) return false
  const restart = drawerVisible
  const provider = settings.agentProvider
  await clearAgent()
  interruptPlanning(provider)
  return restart
}

async function changeDeepSeekKey(key, remove = false) {
  requireActivation('agent')
  if (editBatch) throw settingError('SETTINGS_EDITING')
  try {
    if (remove) await deepSeekKey.remove()
    else await deepSeekKey.save(key)
  } catch (error) { settingFailure(error, 'KEY_STORAGE_FAILED') }
  const restart = settings.agentProvider === 'dsh' ? await refreshSettingsWorkbench() : false
  return { keyStatus:remove ? 'missing' : 'saved', restart }
}

async function updateDefaultSkills() {
  requireActivation('agent')
  if (updatingDefaultSkills) return updatingDefaultSkills.work
  const control = new AbortController()
  const job = { control }
  updatingDefaultSkills = job
  job.work = serial(() => refreshDefaultSkills(control.signal)).finally(() => { updatingDefaultSkills = undefined })
  return job.work
}

async function refreshDefaultSkills(signal) {
  requireActivation('agent')
  if (editBatch) throw settingError('SETTINGS_EDITING')
  try {
    signal.throwIfAborted()
    const { updateCloudEditingSkills } = require(defaultEditingSkillInstaller)
    const result = await updateCloudEditingSkills(
      defaultEditingSkillCache, await workbench.agentsHomes(), activationSigningKeyPath, globalThis.fetch, signal)
    signal.throwIfAborted()
    const restart = result.installed > 0 && await refreshSettingsWorkbench()
    return { ...result, restart }
  } catch (error) {
    if (signal.aborted) throw settingError('SKILLS_CANCELED')
    settingFailure(error, 'SKILLS_FAILED')
  }
}

async function checkApplicationUpdate() {
  if (!appUpdater) throw settingError('UPDATE_UNAVAILABLE')
  try { return await appUpdater.check() }
  catch (error) { settingFailure(error, 'UPDATE_OFFLINE') }
}

async function installApplicationUpdate({ version }) {
  if (!appUpdater) throw settingError('UPDATE_UNAVAILABLE')
  try { return await appUpdater.install(version) }
  catch (error) { settingFailure(error, 'UPDATE_DOWNLOAD_FAILED') }
}

async function pickProject() {
  requireActivation('projects')
  const choice = await dialog.showOpenDialog(editor, { properties: ['openFile'],
    filters: [{ name: 'AIYOUMOVIE', extensions: ['aiyoumovie','room','cutplay'] }] })
  if (choice.canceled) return
  return serial(async () => {
    if (editBatch) throw Error('Wait for the editing batch to finish.')
    const imported = await library.importFile(choice.filePaths[0], reviewImport)
    if (imported) return openProject(imported)
  })
}

async function reviewImport(warnings) {
  const chinese = settings.language === 'zh'
  const messages = {
    captionPartial:['只找到部分字幕。其余字幕需要重新转写。','Only some captions were found. Generate the missing captions again.'],
    captionLegacy:['旧工程没有可移植的字幕文本和修订。请选中相应的音频片段重新生成字幕。','This older project does not contain portable caption text and corrections. Regenerate captions from the related audio clips.'],
    framing:['定格帧、画面位置或缩放在当前 Windows 版本中会回到默认值。','Freeze frames, placement, or zoom will use defaults in this Windows version.'],
    styling:['标题的排版或音频淡变曲线会采用 Windows 默认样式。','Titles or audio fade curves will use the Windows defaults.'],
    ducking:['自动闪避的音量设置无法迁移。','Automatic audio ducking is unavailable in the imported copy.'],
    sequence:['HDR、标记或入出点不会进入这个副本。','HDR, markers, or in/out points will be left out of the copy.'],
    damagedLut:['损坏、过大或超出数量限制的 LUT 已跳过。可在调色区重新应用。','Damaged or oversized LUTs were skipped. Reapply them in the color panel.'],
    missingLut:['找不到或无法读取部分原工程的 LUT。可在调色区重新应用。','Some LUTs from the original project could not be read. Reapply them in the color panel.']
  }
  const detail = warnings.filter(key => Object.hasOwn(messages, key)).map(key => '• ' + messages[key][chinese ? 0 : 1]).join('\n')
  if (!detail) return true
  const result = await dialog.showMessageBox(editor, { type:'warning', defaultId:1, cancelId:0,
    title:chinese ? '工程兼容性' : 'Project compatibility',
    message:chinese ? '请核对导入副本的兼容性差异' : 'Review the compatibility of the imported copy',
    detail, buttons:chinese ? ['取消', '创建副本'] : ['Cancel', 'Create Copy'] })
  return result.response === 1
}

async function saveProjectCopy() {
  ensureEditable('projects')
  const snapshot = copy(project)
  snapshot.projectCover = await library.portableCover(snapshot)
  delete snapshot.coverId
  const choice = await dialog.showSaveDialog(editor, {
    defaultPath: snapshot.title.replace(/[<>:"/\\|?*]/g, '_') + '.aiyoumovie',
    filters: [{ name: 'AIYOUMOVIE', extensions: ['aiyoumovie'] }]
  })
  if (choice.canceled) return
  return serial(async () => {
    requireActivation('projects')
    if (project?.id !== snapshot.id) throw Error('The active project changed.')
    const directory = path.dirname(choice.filePath)
    for (const asset of snapshot.assets) asset.relativePath = path.relative(directory, asset.path)
    await atomicWrite(choice.filePath, snapshot)
    return choice.filePath
  })
}

async function editManually({ method, args = {} }) {
  if (method === 'set_captions' && autoCaptions(args)) {
    const base = await serial(() => { ensureEditable(); return project })
    const control = new AbortController()
    try {
      const prepared = await prepareCaptions(base, args, control.signal)
      return await serial(async () => {
        ensureEditable()
        if (project !== base) {
          throw Error('The project changed during speech recognition. Generate captions again.')
        }
        const next = copy(project)
        const result = await applyEdit(next, method, prepared)
        await update(next)
        return result
      })
    } finally {
      control.abort()
    }
  }
  return serial(async () => {
    ensureEditable()
    const next = copy(project)
    const result = await applyEdit(next,method,args)
    await update(next)
    return result
  })
}

async function editHistory(isUndo) {
  return serial(async () => {
    ensureEditable()
    const from = isUndo ? undo : redo
    const to = isUndo ? redo : undo
    if (!from.length) return
    const current = project
    await update(copy(from.at(-1)), false)
    from.pop()
    to.push(current)
    publishProject()
  })
}

const commands = {
  listProjects: () => library.list(),
  projectCover,
  renameProject,
  pickProjectCover,
  resetProjectCover,
  deleteProject,
  createProject: ({ name }) => serial(async () => {
    if (editBatch) throw Error('Wait for the editing batch to finish.')
    return openProject(await library.create(name))
  }),
  openProject: ({ id }) => serial(async () => openProject(await library.open(id))),
  pickProject,
  saveProjectCopy,
  getSettings: () => settings,
  saveSettings: args => serial(() => saveSettings(args)),
  getSettingsInfo,
  saveDeepSeekKey: ({ key }) => serial(() => changeDeepSeekKey(key)),
  removeDeepSeekKey: () => serial(() => changeDeepSeekKey(undefined, true)),
  updateDefaultSkills,
  checkApplicationUpdate,
  installApplicationUpdate,
  cancelApplicationUpdate: () => appUpdater?.cancel(),
  importMedia,
  searchAudioLibrary:args => audioLibrary.search(args),
  acquireLibraryAudio,
  previewLibraryAudio,
  stopLibraryPreview,
  useLibraryAudioCredit,
  relink,
  previewMedia,
  previewColor,
  transcript: args => transcriptForProject(project?.id,args),
  cancelSpeech: () => { for (const task of speechTasks) task.abort() },
  pickLut: async ({ clipId }) => {
    ensureEditable()
    const choice = await dialog.showOpenDialog(editor,{ properties:['openFile'],filters:[{name:'3D LUT',extensions:['cube']}] })
    if (!choice.canceled) return editManually(clipId
      ? {method:'set_grade',args:{clip_ids:[clipId],look:choice.filePaths[0],enabled:true}}
      : {method:'import_lut',args:{path:choice.filePaths[0]}})
  },
  edit: editManually,
  undo: () => editHistory(true),
  redo: () => editHistory(false),
  exportVideo: exportInDialog,
  cancelExport: () => renderTask?.control.abort(),
  exportFolder: async () => { await files.mkdir(exportDir(), { recursive: true }); await shell.openPath(exportDir()) },
  openAgent,
  configureAgentModels,
  getAgentPlans: () => settings.agentProvider === 'opencode' ? openCodeCards() : [],
  getAgentPlanSteps: ({ id }) => {
    const plan = plans.get(id)
    if (settings.agentProvider === 'opencode' && plan?.provider === 'opencode') return plan.steps
    return []
  },
  agentPlanAction: args => serial(() => cardAction(args, true)),
  downloadAgent,
  cancelAgentDownload: () => components.cancelDSH(),
  cancelDefaultSkills: () => updatingDefaultSkills?.control.abort(),
  hideAgent: () => { drawerVisible = false; syncDrawer() },
  agentBounds: args => {
    if (['x','y','width','height'].some(key => !Number.isFinite(args[key]))) return
    drawerBounds = args
    syncDrawer()
  },
  importSkill: async () => {
    if (editBatch) throw Error('Wait for the editing batch to finish.')
    const result = await dialog.showOpenDialog(editor, { properties: ['openDirectory'] })
    if (result.canceled) return
    const name = await workbench.importSkill(result.filePaths[0])
    agentView?.webContents.reload()
    return name
  },
  focusAgent: () => agentView?.webContents.focus()
}

const commandScopes = new Map(Object.entries({
  projects:['listProjects','projectCover','renameProject','pickProjectCover','resetProjectCover','deleteProject',
    'createProject','openProject','pickProject','saveProjectCopy','getSettings','saveSettings','getSettingsInfo',
    'checkApplicationUpdate','installApplicationUpdate','cancelApplicationUpdate'],
  editing:['edit','undo','redo','pickLut'],
  media:['importMedia','searchAudioLibrary','acquireLibraryAudio','previewLibraryAudio','stopLibraryPreview',
    'useLibraryAudioCredit','relink','previewMedia','previewColor','transcript','cancelSpeech'],
  export:['exportVideo','cancelExport','exportFolder'],
  agent:['openAgent','getAgentPlans','getAgentPlanSteps','agentPlanAction',
    'downloadAgent','cancelAgentDownload','configureAgentModels','hideAgent','agentBounds','importSkill','focusAgent',
    'saveDeepSeekKey','removeDeepSeekKey','updateDefaultSkills','cancelDefaultSkills']
}).flatMap(([scope, methods]) => methods.map(method => [method, scope])))

const activationCommands = {
  activationState: () => ({ ...activation.snapshot(), language: settings.language }),
  activationConfig: () => activation.config(),
  activationLogin: async (data) => {
    await activationCleanup
    return activation.login(data)
  },
  activationRetry: () => activation.retry(),
  activationCancel: () => activation.cancel(),
  activationReset: () => activation.reset(),
  activationLanguage: async ({ language }) => {
    if (language !== 'en' && language !== 'zh') return settings.language
    await activationCleanup
    settings = { ...settings, language }
    await atomicWrite(preferencesFile, settings)
    return language
  }
}

async function lockWorkspace() {
  appUpdater?.cancel()
  updatingDefaultSkills?.control.abort()
  for (const task of speechTasks) task.abort()
  for (const run of planRuns.values()) run.control.abort()
  for (const job of exportJobs) job.control.abort()
  for (const plan of plans.values()) {
    plan.audioControl?.abort()
    plan.captionControl?.abort()
  }
  stopLibraryPreview()
  handles.clear()
  await Promise.allSettled([
    clearAgent(), components.stop(), updatingDefaultSkills?.work,
    ...[...planRuns.values()].map(run => run.work), ...[...exportJobs].map(job => job.work)
  ])
  await serial(() => openProject(undefined), true)
}

function syncActivationScreen() {
  screenTail = screenTail.catch(() => {}).then(async () => {
    if (activation.active) await activationCleanup
    if (editor.isDestroyed() || quitApproved) return
    const filename = activation.active ? 'index.html' : 'activation.html'
    if (currentPage === filename) return
    currentPage = filename
    workspaceActive = activation.active
    try { await editor.loadFile(path.join(appDir, 'renderer', filename)) }
    catch (error) { currentPage = undefined; throw error }
  })
  return screenTail
}

let lastActivationCheck = 0
function checkActiveDevice() {
  if (!activation.active || quitApproved || Date.now() - lastActivationCheck < 10000) return
  lastActivationCheck = Date.now()
  void activation.check().catch(() => {})
}

async function boot() {
  await files.mkdir(userData, { recursive: true })
  try { settings = { ...settings, ...JSON.parse(await files.readFile(preferencesFile, 'utf8')) } } catch { /* First launch. */ }
  settings.agentProvider = 'dsh'
  if (win && process.arch === 'x64') {
    appUpdater = createUpdater({
      version:app.getVersion(),
      tempDirectory:app.getPath('temp'),
      signingKeyPath:activationSigningKeyPath,
      fetchURL:(url, options) => net.fetch(url, options),
      openPath:file => {
        requireActivation('projects')
        return shell.openPath(file)
      },
      onProgress:progress => send('movie:applicationUpdate', { progress })
    })
  }
  workbench = createWorkbench({
    runtimeDirectory: components.dshDirectory,
    profileDirectory: path.join(resourceDir, 'AgentSetup'),
    defaultSkills: {
      installer:defaultEditingSkillInstaller,
      cache:defaultEditingSkillCache,
      onProgress: state => send('movie:agentSetup', state),
    },
    readDeepSeekKey:() => deepSeekKey.read().catch(() => undefined),
    homeDirectory: agentHome, edit: runMCP,
    onExit: (projectId, message, provider) => {
      if (project?.id !== projectId) return
      interruptPlanning(provider)
      void clearAgent()
      send('movie:agentError', message)
    }
  })
  protocol.handle('movie-media', serveMedia)
  ipcMain.handle('movie:invoke', (event, method, args) => {
    if (event.sender !== editor?.webContents || event.senderFrame !== event.sender.mainFrame ||
        typeof method !== 'string') throw Error('Unknown editor command.')
    const page = new URL(event.senderFrame.url)
    if (page.protocol !== 'file:' || path.posix.basename(page.pathname) !== currentPage) throw Error('Invalid editor page.')
    if (currentPage === 'activation.html' && Object.hasOwn(activationCommands, method)) return activationCommands[method](args ?? {})
    requireActivation()
    if (currentPage !== 'index.html') throw Error('Invalid editor page.')
    if (method === 'activationLogout') return activation.logout()
    const scope = commandScopes.get(method)
    if (!scope || !Object.hasOwn(commands, method)) throw Error('Unknown editor command.')
    requireActivation(scope)
    return commands[method](args ?? {})
  })
  ipcMain.handle('movie:cardAction', (event, data) => {
    if (!activation.permits('agent')) return settings.language === 'en' ? 'Agent requires valid authorization.' : 'Agent 需要有效授权。'
    if (event.sender !== agentView?.webContents || event.senderFrame !== event.sender.mainFrame) return 'Invalid editor view.'
    if (!workbench.origin || new URL(event.senderFrame.url).origin !== workbench.origin) return 'Invalid workbench origin.'
    return serial(() => cardAction(data ?? {}))
  })
  editor = new BrowserWindow({
    width: 1480, height: 900, minWidth: 900, minHeight: 600, show: false,
    title: 'AIYOUMOVIE', backgroundColor: '#17191d', icon: path.join(appDir, 'renderer', 'brand.png'),
    webPreferences: { preload: path.join(appDir, 'preload.cjs'), contextIsolation: true, nodeIntegration: false, sandbox: true }
  })
  editor.webContents.on('will-navigate', event => event.preventDefault())
  editor.webContents.setWindowOpenHandler(() => ({ action: 'deny' }))
  editor.on('focus', checkActiveDevice)
  editor.once('closed', () => clearInterval(verifyTimer))
  editor.on('close', event => {
    appUpdater?.cancel()
    if (!quitApproved && (planRuns.size || exportJobs.size || speechTasks.size || startingAgent || agentView || components.installing || updatingDefaultSkills)) {
      event.preventDefault()
      quitApproved = true
      for (const run of planRuns.values()) run.control.abort()
      for (const job of exportJobs) job.control.abort()
      for (const task of speechTasks) task.abort()
      updatingDefaultSkills?.control.abort()
      void Promise.allSettled([
        clearAgent(), components.stop(), editBatchTail, updatingDefaultSkills?.work,
        ...[...planRuns.values()].map(run => run.work), ...[...exportJobs].map(job => job.work)
      ]).then(() => editor.close())
    }
  })
  editor.once('ready-to-show', () => editor.show())
  Menu.setApplicationMenu(null)
  await syncActivationScreen()
  void activation.check().catch(() => {})
  verifyTimer = setInterval(checkActiveDevice, 90000)
}

if (!app.requestSingleInstanceLock()) app.quit()
else {
  app.on('second-instance', () => {
    if (editor?.isMinimized()) editor.restore()
    editor?.focus()
  })
  app.whenReady().then(boot).catch(error => { dialog.showErrorBox('AIYOUMOVIE', error.message); app.quit() })
  app.on('window-all-closed', () => app.quit())
}
