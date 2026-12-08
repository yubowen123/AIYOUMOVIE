import { createInterface } from 'node:readline'

export const name = 'aiyoumovie-web'

const editorCredential = 'DSH_AIYOUMOVIE_MCP_TOKEN'
const editorToolPrefix = 'mcp__aiyoumovie__'
const audioLibraryInstructions = 'For requested music or sound effects, use search_audio_library to find a suitable track. ' +
  'Look in the downloaded library and catalog first, or search Commons when useful. Use a returned audio_id ' +
  'with import_audio_asset and the current plan_id, then place the returned asset_id with add_clip on the ' +
  'intended audio track. Use the reported duration and preserve any required attribution in the plan and delivery summary.'
const windowsInstructions = [
  'You are the AIYOUMOVIE Windows editing assistant. Start with get_project and list_media. ' +
    'Use the person’s description and the known media metadata to decide how to edit. If material is missing, ' +
    'ask the person to import it in the editor. Never claim to have seen uninspected footage.',
  'For any edit or export, use begin_edit_plan then stage all requested work using its plan_id. ' +
    'Inspect the draft through editor MCP, reuse returned clip IDs and submit the complete plan once. ' +
    'When the person requests advice only or has enabled DSH Plan mode, leave the timeline untouched.',
  'Place one shot at a time using add_clip with source_start, duration, timeline start, and track. ' +
    'Use split_clip, trim_clip, or move_clip for existing pieces. Use separate audio tracks for ' +
    'dialogue and BGM when the media is available. Adjust levels and fades with set_audio.',
  audioLibraryInstructions,
  'Use get_transcript for timed dialogue, and set_captions with clip_ids to turn speech into linked subtitles. ' +
    'Use explicit cues for dialogue with verified text and timeline timing. Never invent transcript text.',
  'Use list_looks and set_grade for color, import_lut for a provided local 3D .cube file, ' +
    'set_speed_ramp with source-time control points for retiming, and set_transition for dissolve, dip to black, or wipe.',
  'A turn failure does not approve or silently resume a plan. Use resume_edit_plan only after the person ' +
    'enables resume for the provided plan ID. Read what already exists and stage the remaining work.',
  'Once the full draft is ready, summarize its concrete changes and ask the person to click Execute in ' +
    'AIYOUMOVIE. Only the user’s button can apply edits or start planned output. Report actual completion ' +
    'only after get_edit_plan_status confirms it. Reply in the person’s language.',
]
const stagedTools = new Set([
  'add_clip', 'add_title', 'move_clip', 'trim_clip', 'set_speed', 'set_speed_ramp',
  'set_captions', 'split_clip', 'delete_clips', 'set_grade', 'set_audio', 'set_transition',
  'add_track', 'set_sequence', 'set_marker', 'delete_markers', 'set_in_out', 'set_transform',
  'set_title_style', 'freeze_frame', 'reverse_clip', 'detach_audio', 'duplicate_clip',
  'set_track', 'add_solid', 'set_solid_color', 'remove_track', 'close_gaps', 'mix_audio',
  'import_media', 'import_audio_asset', 'import_lut', 'download_media', 'save_project', 'export', 'history',
  'resume_edit_plan', 'submit_edit_plan',
])

function returnedPlanId(result) {
  const block = result.value?.content?.[0]
  if (block?.type !== 'text' || typeof block.text !== 'string' || block.text.length > 2048) return
  try {
    return JSON.parse(block.text)?.plan_id
  } catch {
    return undefined
  }
}

function terminalOutcome(reason) {
  switch (reason.kind) {
  case 'completed': return { kind: 'finished' }
  case 'aborted':
  case 'interrupted': return { kind: 'cancelled' }
  case 'error': {
    const code = reason.error?.code
    return typeof code === 'string' && /^[A-Z0-9_-]{1,64}$/.test(code)
      ? { kind: 'failed', code }
      : { kind: 'failed' }
  }
  case 'blocked': return { kind: 'failed', code: 'BLOCKED' }
  case 'max-tokens': return { kind: 'failed', code: 'MAX_TOKENS' }
  }
}

function observeEditorTurns(ctx, url, credential) {
  const turns = new WeakMap()
  let notificationTail = Promise.resolve()

  function notify(method, params) {
    const body = JSON.stringify({ jsonrpc: '2.0', method, params })
    notificationTail = notificationTail.then(async () => {
      const response = await fetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${credential}` },
        body,
        redirect: 'error',
        signal: AbortSignal.timeout(3000),
      })
      if (response.status !== 202) ctx.logger.warn('AIYOUMOVIE did not accept a DSH editor notification.')
    }).catch(() => ctx.logger.warn('Could not confirm delivery of a DSH editor notification to AIYOUMOVIE.'))
  }

  ctx.on('tools/result', (execution, result) => {
    if (result.isError || !execution.name.startsWith(editorToolPrefix)) return
    const session = execution.agent?.session
    const turn = turns.get(session)
    if (!turn) return

    const tool = execution.name.slice(editorToolPrefix.length)
    let planId
    if (tool === 'begin_edit_plan') {
      planId = returnedPlanId(result)
    } else if (stagedTools.has(tool) || (tool === 'media_library' && execution.arguments?.action === 'remove')) {
      planId = execution.arguments?.plan_id
    }
    if (typeof planId !== 'string' || !/^[a-f0-9]{32}$/.test(planId)) return
    if (tool === 'begin_edit_plan' && !turn.planIds.has(planId) &&
        typeof session.id === 'string' && /^[A-Za-z0-9_-]{1,128}$/.test(session.id)) {
      notify('movie/plan_bound', { plan_id: planId, session_id: session.id, turn: turn.number })
    }
    turn.planIds.add(planId)
  })

  ctx.on('session/event', (session, event) => {
    // Restored, repaired, and fork-seed history cannot settle a live editor plan.
    if (event.seq < session.firstLiveSeq) return
    if (event.type === 'turn/start') {
      turns.set(session, { number: event.data.turn, planIds: new Set() })
      return
    }
    if (event.type !== 'turn/end') return
    const turn = turns.get(session)
    if (turn?.number !== event.data.turn) return
    turns.delete(session)
    if (!turn.planIds.size) return

    const outcome = terminalOutcome(event.data.reason)
    if (!outcome) return
    notify('movie/turn_ended', { ...outcome, plan_ids: [...turn.planIds] })
  })
}

function synchronizeLocale(ctx, initial) {
  ctx.inject(['settings'], child => {
    child.effect(() => {
      const input = createInterface({ input: process.stdin, terminal: false })
      let requested = initial === 'zh' || initial === 'en' ? initial : undefined
      let applied
      let pending = Promise.resolve()
      let disposed = false
      function update() {
        pending = pending.then(async () => {
          if (disposed || (requested && requested === applied)) return
          const form = child.settings.describe().find(form => form.ns === 'locale')
          if (!form) return
          const locale = requested ?? form.value.preference ?? 'zh'
          if (form.value.preference !== locale) {
            await child.settings.update('locale', { preference: locale })
          }
          applied = locale
        }).catch(() => child.logger.warn('Could not apply the AIYOUMOVIE interface language.'))
      }
      input.on('line', locale => {
        if (locale !== 'zh' && locale !== 'en') return
        requested = locale
        update()
      })
      // The locale form can be registered after this overlay's settings injection.
      child.on('settings/document-updated', ns => {
        if (ns === 'locale') update()
      })
      update()
      return () => {
        disposed = true
        input.close()
      }
    })
  })
}

export async function apply(ctx) {
  const value = process.env.AIYOUMOVIE_MCP_URL
  const credential = process.env[editorCredential]
  const title = process.env.AIYOUMOVIE_PROJECT_TITLE?.trim() || 'AIYOUMOVIE'
  const url = value ? new URL(value) : null
  if (!url || url.protocol !== 'http:' || url.hostname !== '127.0.0.1'
      || !url.port || url.pathname !== '/movie-agent' || url.username || url.password || url.search || url.hash
      || !credential) {
    throw new Error('The project editor MCP endpoint and credential are required.')
  }

  ctx.mcpManager.register('aiyoumovie', {
    transport: 'streamable-http',
    url: url.href,
    headers: { Authorization: 'Bearer ${credential:DSH_AIYOUMOVIE_MCP_TOKEN}' },
    startupTimeoutMs: 8_000,
    toolCallTimeoutMs: process.env.AIYOUMOVIE_EDITOR_PLATFORM === 'windows' ? 900_000 : 300_000,
  })
  observeEditorTurns(ctx, url, credential)
  synchronizeLocale(ctx, process.env.AIYOUMOVIE_LOCALE)

  ctx.systemPrompt.section({
    name: 'aiyoumovie:project-editing',
    order: 3100,
    interpolate: false,
    text: (process.env.AIYOUMOVIE_EDITOR_PLATFORM === 'windows' ? windowsInstructions : [
      'You are the AIYOUMOVIE editing assistant. Start with get_project and list_media. Inspect the ' +
        'relevant material before committing to shot content, speech, music, or timing. Use the user\'s ' +
        'references, tool-returned metadata or transcript, and frames the active model can inspect. Do not ' +
        'invent footage, words, or beats.',
      'Use editor MCP readbacks for the plan, timeline, and caption timing. Live project files do not ' +
        'contain the unsubmitted draft. Use get_project with plan_id to inspect it, without reading ' +
        'application binaries or recovery folders for draft state.',
      'For an edit, import, save, or export request, begin one draft with begin_edit_plan. Pass its plan_id ' +
        'to each planned operation and to reads of the draft. Reuse returned provisional clip IDs for ' +
        'dependent steps. If the user asks only for advice or a plan, or DSH Plan mode is active, respect ' +
        'that review and leave the live project untouched.',
      'When the user explicitly asks to continue an interrupted draft, use resume_edit_plan with the same ' +
        'plan_id they supplied after they enabled it in the drawer. Read the preserved draft with ' +
        'get_project and review pending requirements before adding steps. A failed turn is neither an ' +
        'approved plan nor a request to retry.',
      'Build requested picture edits shot by shot. For each new placement, call add_clip for one specific ' +
        'asset with its source_start, duration, timeline start, and track. Order the shots to match the ' +
        'requested sequence and continuity. Use trim_clip or split_clip for the precise changes needed on ' +
        'existing pieces. Check returned timing and linked audio IDs, honor locked tracks, and avoid ' +
        'accidental overwrites.',
      'When a beat-led cut is requested and matching music exists, analyze that music with analyze_media. ' +
        'Use returned bar_starts as anchors and use first_beat and beat_length only as an estimated grid ' +
        'between them. Map source beats through the music clip\'s source offset, timeline placement, and ' +
        'speed, then align cuts to frame boundaries without breaking an essential action or spoken phrase. If ' +
        'beat evidence is unavailable, cut to documented action or speech rhythm and report the limitation.',
      'Stage each requested audio placement with an asset, source range, timeline start, and track. Keep ' +
        'linked source sound in sync unless the request requires separation. Keep BGM on its own track, ' +
        'separate from dialogue or original sound. Choose suitable verified music and set gain and fades with ' +
        'set_audio on the intended audio clip IDs. Use mix_audio duck under a separate voice track when ' +
        'overlap calls for it. If the library has no suitable music, report it and ask for it if required. Do not add ' +
        'unrelated music or mix changes.',
      audioLibraryInstructions,
      'For requested speech captions, use only verified dialogue or narration clip IDs, excluding BGM and ' +
        'effects. Use get_transcript when speech timing or wording needs checking. Stage set_captions for ' +
        'those speech clips and check the returned timed blocks. Use the requested size, position, highlight, ' +
        'and visibility or choose readable settings for a new track. Preserve an existing style unless the ' +
        'request changes it. Fix individual blocks by returned timeline time only when the correction has a ' +
        'source. If transcription is unavailable, report what could not be captioned rather than inventing ' +
        'text.',
      'Read the draft with get_project to check the requested order, clip bounds, tracks, caption settings, ' +
        'and mix. Queue requested saves or exports and call submit_edit_plan once the requested plan is ' +
        'ready. If a required step is still blocked, explain the missing input before presenting the plan as ' +
        'complete. Summarize the concrete changes and direct the user to click Execute in AIYOUMOVIE. Only ' +
        'that native confirmation applies edits and outputs. Report completion only after ' +
        'get_edit_plan_status confirms it. Reply in the user\'s language.',
    ]).join('\n'),
  })

  const workspace = await ctx.workspaceRegistry.create(process.cwd(), title)
  if (workspace.title !== title) await workspace.setTitle(title)
  ctx.inject(['webServer'], child => {
    child.effect(() => child.webServer.register({
      kind: 'exact',
      path: '/aiyoumovie/project-workspace',
      auth: 'required',
      handler(request, response) {
        if (request.method !== 'GET') {
          response.writeHead(405, { Allow: 'GET' }).end()
          return
        }
        response.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' })
        response.end(JSON.stringify({ workspaceId: workspace.id }))
      },
    }))
  })
}
