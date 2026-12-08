window.__ModuleLoader__.load({
  id: 'aiyoumovie-composer-skills',
  factory(require) {
    const { createElement: h, useEffect, useState, useSyncExternalStore } = require('react')
    const { Button, Menu, Modal } = require('@deepseek-ai/dsh-client-ui-primitives/client')
    const namespace = 'aiyoumovie-skills'
    const zh = {
      search: '搜索 Skills', clear: '清空搜索', loading: '正在读取 Skills…',
      empty: '当前对话暂无可用 Skills', noMatches: '没有匹配的 Skills',
      failed: '无法读取 Skills，请关闭菜单后重试。', blocked: '当前草稿暂时不可编辑，请稍后选择 Skill。',
      signIn: '登录 DeepSeek', modelSettings: '添加模型或设置 API Key', close: '关闭',
      connectModel: '连接模型以使用 Agent', connectHint: '登录 DeepSeek，或设置 API Key 以启用剪辑对话。',
      useApiKey: '使用 API Key', checkingAccess: '正在检查模型连接…', modelAccessFailed: '暂时无法检查模型连接。', retry: '重试',
    }
    const en = {
      search: 'Search Skills', clear: 'Clear search', loading: 'Loading Skills…',
      empty: 'No Skills available for this conversation', noMatches: 'No matching Skills',
      failed: 'Could not load Skills. Close the menu and try again.', blocked: 'The draft is busy. Try choosing a Skill again shortly.',
      signIn: 'Sign in to DeepSeek', modelSettings: 'Add models or set an API key', close: 'Close',
      connectModel: 'Connect a model to use Agent', connectHint: 'Sign in to DeepSeek or set an API key to enable editing chat.',
      useApiKey: 'Use an API key', checkingAccess: 'Checking model connections…', modelAccessFailed: 'Could not check model connections.', retry: 'Retry',
    }

    function bindProjectWorkspace(ctx) {
      ctx.effect(() => {
        const lifetime = new AbortController()
        const style = document.createElement('style')
        document.head.append(style)
        const conversation = ctx.locale.bind('conversation')
        const workspaceLabels = ctx.locale.bind('workspace')
        const workspaceRow = '[data-sidebar-list-area] [data-row-key^="workspace:"]'
        let workspaceId
        let pending = false
        let scheduled = false

        function reconcile() {
          const workspaceList = ctx.workspaces.list.getSnapshot()
          const sessionList = ctx.sessions.list.getSnapshot()
          const workspace = workspaceList.items.find(row => row.workspaceId === workspaceId)
          const memberIds = new Set(workspace?.sessionIds ?? [])
          function belongsToProject(row) {
            const visited = new Set()
            while (row && workspace && !visited.has(row.id)) {
              if (memberIds.has(row.id) || row.cwd === workspace.path) return true
              visited.add(row.id)
              row = sessionList.byId[row.parentId]
            }
            return false
          }
          const chooser = CSS.escape(conversation('hero.chooseWorkspace'))
          const add = CSS.escape(workspaceLabels('workspace.add'))
          const hidden = [
            `[data-conversation-content] button[aria-label="${chooser}"]`,
            `[data-sidebar-workspace-header] button[aria-label="${add}"]`,
            `${workspaceRow} button[aria-haspopup="menu"]`,
          ]
          if (workspace) {
            const owner = `[data-row-key="${CSS.escape(`workspace:${workspaceId}`)}"]`
            // Keep the project group and its conversation history, including flat/search views.
            hidden.push(`${workspaceRow}:not(${owner})`)
            const sessionRows = sessionList.ids.filter(id => belongsToProject(sessionList.byId[id]))
              .map(id => `[data-row-key="${CSS.escape(`session:${id}`)}"]`)
            hidden.push(`[data-sidebar-list-area] [data-row-key^="session:"]${sessionRows.length ? `:not(:is(${sessionRows.join(',')}))` : ''}`)
          }
          const css = `${hidden.join(',')} { display: none !important; }`
          if (style.textContent !== css) style.textContent = css

          if (pending || !workspace || workspaceList.phase !== 'ready' || sessionList.phase !== 'ready') return
          const current = sessionList.ids.map(id => sessionList.byId[id])
            .find(row => (row?.retainedBy.mainView ?? 0) > 0)
          if (belongsToProject(current)) return

          // Restore this project's latest conversation if DSH had selected a legacy directory.
          const archive = new Set(workspaceList.archivedSessionIds)
          const latest = [...memberIds].map(id => sessionList.byId[id])
            .filter(row => row && !row.blank && !archive.has(row.id))
            .sort((left, right) => right.updatedAt - left.updatedAt)[0]
          if (latest) {
            ctx.uiWorkspace.openSession(latest.id)
          } else {
            pending = true
            void ctx.uiWorkspace.openWorkspace(workspaceId).catch(error => {
              if (!lifetime.signal.aborted) console.warn('Could not open the project conversation:', error)
            }).finally(() => { pending = false })
          }
        }

        function schedule() {
          if (scheduled || lifetime.signal.aborted) return
          scheduled = true
          queueMicrotask(() => {
            scheduled = false
            if (!lifetime.signal.aborted) reconcile()
          })
        }

        const dispose = [ctx.locale.subscribe(schedule), ctx.workspaces.list.subscribe(schedule), ctx.sessions.list.subscribe(schedule)]
        function suppressWorkspaceMenu(event) {
          if (!event.target.closest?.(workspaceRow)) return
          if (event.type === 'keydown' && event.key !== 'ContextMenu' && !(event.shiftKey && event.key === 'F10')) return
          event.preventDefault()
          event.stopPropagation()
        }
        document.addEventListener('contextmenu', suppressWorkspaceMenu, { capture: true, signal: lifetime.signal })
        document.addEventListener('keydown', suppressWorkspaceMenu, { capture: true, signal: lifetime.signal })
        schedule()
        void fetch('/aiyoumovie/project-workspace', { signal: lifetime.signal }).then(async response => {
          if (!response.ok) throw Error('Project workspace is unavailable.')
          const activeProject = await response.json()
          if (typeof activeProject.workspaceId !== 'string' || !activeProject.workspaceId) throw Error('Invalid project workspace.')
          workspaceId = activeProject.workspaceId
          schedule()
        }).catch(error => {
          if (!lifetime.signal.aborted) console.warn('Could not bind the project workspace:', error)
        })
        return () => {
          lifetime.abort()
          for (const stop of dispose) stop()
          style.remove()
        }
      }, 'AIYOUMOVIE project workspace')
    }

    function SkillsPicker({ sessionId, loadSkills, insertSkill, useInput, t }) {
      const [open, setOpen] = useState(false)
      const [query, setQuery] = useState('')
      const [catalog, setCatalog] = useState({ status: 'loading', entries: [] })
      const phase = useInput(input => input.phase)
      useEffect(() => {
        if (!open) return
        const abort = new AbortController()
        setCatalog({ status: 'loading', entries: [] })
        loadSkills(sessionId, abort.signal).then(entries => {
          if (!abort.signal.aborted) setCatalog({ status: 'ready', entries })
        }).catch(() => {
          if (!abort.signal.aborted) setCatalog({ status: 'failed', entries: [] })
        })
        return () => abort.abort()
      }, [sessionId, open, loadSkills])

      const search = query.trim().toLowerCase()
      const items = catalog.entries.filter(skill =>
        `${skill.name}\n${skill.description}`.toLowerCase().includes(search)
      ).map(skill => ({
        id: skill.name,
        label: h('span', { title: skill.description }, `/${skill.name}`),
      }))
      const empty = catalog.status === 'loading' ? t('loading')
        : catalog.status === 'failed' ? t('failed') : search ? t('noMatches') : t('empty')

      return h(Menu, {
        open, items, side: 'top', dense: true, portal: true, maxVisibleRows: 8,
        search: { label: t('search'), clearLabel: t('clear'), value: query, onChange: setQuery, emptyMessage: empty },
        anchor: h(Button, {
          variant: 'toolbar', size: 'sm', disabled: phase !== 'plain',
          'aria-label': 'Skills', 'aria-haspopup': 'menu', 'aria-expanded': open,
          onMouseDown: event => event.preventDefault(),
          onClick: () => { setQuery(''); setOpen(!open) },
        }, 'Skills'),
        onClose: () => setOpen(false),
        onSelect: name => {
          setOpen(false)
          if (items.some(item => item.id === name)) insertSkill(name)
        },
      })
    }

    function apply(ctx) {
      ctx.effect(() => ctx.locale.register(namespace, { zh, en }), 'AIYOUMOVIE composer labels')
      bindProjectWorkspace(ctx)
      const t = ctx.locale.bind(namespace)
      const listeners = new Set()
      let state = { access: 'checking', dialog: null }
      const publish = update => {
        state = { ...state, ...update }
        for (const listener of listeners) listener()
      }
      const snapshot = () => state
      const subscribe = listener => {
        listeners.add(listener)
        return () => { listeners.delete(listener) }
      }
      const openModels = () => publish({ dialog: 'models' })
      const openSetup = () => publish({ dialog: 'setup' })
      const closeModels = () => publish({ dialog: null })
      let refreshAccess
      ctx.effect(() => {
        let active = true
        let pending = false
        let refreshAgain = false
        const owned = new Map()
        const { blocks } = ctx.conversation
        function release(id, block) {
          if (blocks.storeFor(id).getSnapshot() === block) blocks.set(id, undefined)
        }
        function syncInput() {
          const list = ctx.sessions.list.getSnapshot()
          const open = new Set(list.ids.filter(id => list.byId[id]?.retainedBy.mainView > 0))
          for (const [id, block] of owned) {
            if (state.access !== 'ready' && open.has(id)) continue
            release(id, block)
            owned.delete(id)
          }
          if (state.access === 'ready') return
          const reason = t(state.access === 'checking' ? 'checkingAccess'
            : state.access === 'failed' ? 'modelAccessFailed' : 'connectModel')
          for (const id of open) {
            const existing = blocks.storeFor(id).getSnapshot()
            if ((existing && existing !== owned.get(id)) || existing?.reason === reason) continue
            const block = { reason }
            blocks.set(id, block)
            owned.set(id, block)
          }
        }
        async function check() {
          pending = true
          do {
            refreshAgain = false
            let access = 'failed'
            try {
              const result = await ctx.remote.session.modelCatalog()
              if (result.ok) access = result.value.groups.some(group => group.models.length > 0) ? 'ready' : 'missing'
            } catch { /* The persistent prompt offers a retry after a connection failure. */ }
            if (!active || refreshAgain) continue
            const previous = state.access
            let dialog = state.dialog
            if (access === 'missing' && (previous === 'checking' || previous === 'ready') && !dialog) dialog = 'setup'
            if (access === 'ready' && ['setup', 'required-models'].includes(dialog)) dialog = null
            if (access !== previous || dialog !== state.dialog) publish({ access, dialog })
            syncInput()
          } while (active && refreshAgain)
          pending = false
        }
        refreshAccess = () => {
          if (!active) return
          if (pending) refreshAgain = true
          else void check()
        }
        const disposers = [
          ctx.sessions.list.subscribe(syncInput), ctx.locale.subscribe(syncInput),
          ctx.on('connection/reset', () => { publish({ access: 'checking' }); syncInput(); refreshAccess() }),
          ctx.on('account-ui/change', (_account, changed) => { if (changed) refreshAccess() }),
          ...['llm/adapters-updated', 'llm/models-updated', 'settings/document-updated',
            'credentials/record-updated', 'credentials/reference-updated']
            .map(event => ctx.remote.$on(event, refreshAccess)),
        ]
        syncInput()
        refreshAccess()
        return () => {
          active = false
          for (const dispose of disposers) dispose()
          for (const [id, block] of owned) release(id, block)
        }
      }, 'AIYOUMOVIE model access')
      ctx.effect(() => {
        const openFromSettings = () => {
          delete globalThis.__aiyoumovieConfigureModels
          openModels()
        }
        document.addEventListener('aiyoumovie:configure-models', openFromSettings)
        if (globalThis.__aiyoumovieConfigureModels === true) openFromSettings()
        return () => document.removeEventListener('aiyoumovie:configure-models', openFromSettings)
      }, 'AIYOUMOVIE model settings navigation')
      const menuSlot = 'conversation.input.model.options'
      ctx.slots.inject(menuSlot, () => ctx.slots.register({
        name: menuSlot, id: 'aiyoumovie.model-connections', locale: namespace,
      }, ({ dismiss, t }) => {
        const account = ctx.get('accountSignIn')
        const signedIn = ctx.get('accountUi')?.getSnapshot().view?.status === 'credential-stored'
        const row = (label, action) => h(Button, {
          role: 'menuitem', variant: 'toolbar', size: 'sm',
          style: { justifyContent: 'flex-start', width: '100%' },
          onClick: () => { dismiss(); action() },
        }, label)
        return h('div', null,
          account && !signedIn ? row(t('signIn'), () => account.open()) : null,
          row(t('modelSettings'), openModels))
      }))
      ctx.slots.inject('shell.overlay', () => ctx.slots.register({
        name: 'shell.overlay', id: 'aiyoumovie.model-settings', locale: namespace,
      }, ({ renderFactorySlot, t }) => {
        const { dialog } = useSyncExternalStore(subscribe, snapshot)
        const account = ctx.get('accountSignIn')
        const signedIn = ctx.get('accountUi')?.getSnapshot().view?.status === 'credential-stored'
        if (!dialog) return null
        const setup = dialog === 'setup'
        const signIn = account && !signedIn ? h(Button, {
          variant: setup ? 'primary' : 'toolbar', size: 'sm',
          onClick: () => { closeModels(); account.open() },
        }, t('signIn')) : null
        return h(Modal, {
          open: true, onClose: closeModels, title: t(setup ? 'connectModel' : 'modelSettings'), closeLabel: t('close'),
          description: setup ? t('connectHint') : undefined,
          shortcutModal: 'settings',
        }, setup ? h('div', { style: { display: 'flex', flexWrap: 'wrap', gap: 8 } },
          signIn, h(Button, { size: 'sm', onClick: () => publish({ dialog: 'required-models' }) }, t('useApiKey')))
          : h('div', { style: { maxHeight: '65vh', overflow: 'auto' } },
            signIn, renderFactorySlot('settings.section.view', { id: 'models', close: closeModels })))
      }))
      const dock = 'conversation.input.dock'
      ctx.slots.inject(dock, () => ctx.slots.register({
        name: dock, id: 'aiyoumovie.model-access', locale: namespace,
      }, ({ t }) => {
        const { access } = useSyncExternalStore(subscribe, snapshot)
        if (access === 'ready' || access === 'checking') return null
        return h('div', { style: { display: 'flex', gap: 8, flexWrap: 'wrap', padding: '4px 8px' } },
          h(Button, { variant: 'toolbar', size: 'sm', onClick: openSetup }, t('connectModel')),
          access === 'failed' ? h(Button, { variant: 'toolbar', size: 'sm', onClick: refreshAccess }, t('retry')) : null)
      }))
      const loadSkills = (sessionId, signal) => ctx.sessions.using(sessionId, { source: 'skillCatalog', signal }, async reference => {
        signal.throwIfAborted()
        if (reference.binding.session.getSnapshot().openState !== 'open') throw Error('Session is unavailable.')
        const result = await ctx.remote.skills.list({ sessionId }, signal)
        if (!result.ok) throw Error('Skill catalog is unavailable.')
        return result.value.skills
      })
      const slot = 'conversation.input.left'
      ctx.slots.inject(slot, () => ctx.slots.register({
        name: slot, id: 'aiyoumovie.skills', locale: namespace,
        inject: sessionId => ({ sessionId, loadSkills }),
      }, props => h(SkillsPicker, {
        ...props, key: props.sessionId,
        insertSkill(name) {
          const binding = ctx.sessions.binding(props.sessionId)
          if (!binding) return
          const input = ctx.conversation.input.for(binding.ctx)
          const { draft, phase } = input.state.getSnapshot()
          const alreadySelected = [...draft.matchAll(/(^|\s)\/([a-z0-9]+(?:-[a-z0-9]+)*)(?=\s|$)/g)].some(match => match[2] === name)
          if (!alreadySelected) {
            const span = props.inputActions.captureInsertion()
            if (phase !== 'plain' || !input.canInsertReferences() ||
                !props.inputActions.insertText(`${draft ? ' ' : ''}/${name} `, { ...span, start: span.end })) {
              input.notify('info', t('blocked'))
            }
          }
          queueMicrotask(() => {
            if (ctx.sessions.binding(props.sessionId) === binding) input.focus()
          })
        },
      })))
    }

    return { inject: ['slots', 'sessions', 'workspaces', 'uiWorkspace', 'locale', 'conversation', 'remote', 'remote.skills', 'remote.session'], apply }
  },
})
