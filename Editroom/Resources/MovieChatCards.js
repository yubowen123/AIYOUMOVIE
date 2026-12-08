(() => {
  'use strict'

  if (location.protocol !== 'http:' || location.hostname !== '127.0.0.1') return

  const selector = '[data-conversation-content][data-conversation-session]'
  const cards = new Map()
  let scheduled = false
  const style = `
    :host { display: block; min-width: 0; margin: 8px 0 12px; }
    article {
      display: grid; gap: 9px; padding: 12px 13px;
      color: var(--dsw-alias-label-primary, CanvasText);
      background: color-mix(in srgb, currentColor 4%, Canvas);
      border: 1px solid var(--dsw-alias-border-l2, GrayText);
      border-radius: 10px; font: inherit; font-size: 12px; line-height: 1.48;
    }
    header { display: flex; align-items: baseline; gap: 9px; justify-content: space-between; }
    h3, p, ol, ul { margin: 0; }
    h3 { font-size: 13px; font-weight: 650; }
    small, .message { color: var(--dsw-alias-label-secondary, GrayText); }
    small { flex-shrink: 0; font-size: 11px; }
    p, li { overflow-wrap: anywhere; }
    footer { display: flex; flex-wrap: wrap; gap: 7px; justify-content: flex-end; }
    button {
      border: 1px solid var(--dsw-alias-border-l2, GrayText); color: inherit;
      background: transparent; border-radius: 6px; padding: 4px 9px; font: inherit; cursor: pointer;
    }
    button:hover { background: color-mix(in srgb, currentColor 8%, transparent); }
    button.primary { background: #225aaf; border-color: #225aaf; color: white; }
    button.primary:hover { background: #184f9e; }
    button:disabled { opacity: .55; cursor: default; }
    progress { display: block; width: 100%; height: 7px; accent-color: #4679c9; }
    .activity, ol { max-height: 136px; overflow-y: auto; overscroll-behavior: contain; }
    .activity { padding: 6px 8px; background: color-mix(in srgb, currentColor 4%, transparent); border-radius: 6px; }
    li + li { margin-top: 4px; }
    summary { cursor: pointer; }
    ol { padding: 7px 0 1px 21px; }
  `
  const phases = {
    planning: ['正在规划', 'Planning'],
    interrupted: ['规划中断', 'Planning Interrupted'],
    awaiting_confirmation: ['等待确认', 'Awaiting Confirmation'],
    executing: ['正在执行', 'Editing'],
    finished: ['剪辑已完成', 'Edit Complete'],
    failed: ['剪辑已停止', 'Edit Stopped'],
  }

  function text(record, chinese, english) {
    return record.language === 'en' ? english : chinese
  }

  function element(tag, text, className) {
    const node = document.createElement(tag)
    if (text) node.textContent = text
    if (className) node.className = className
    return node
  }

  function button(record, title, action, primary = false) {
    const control = element('button', title, primary ? 'primary' : '')
    control.type = 'button'
    control.addEventListener('click', async event => {
      const hostSession = record.host.closest(selector)?.dataset.conversationSession
      if (!event.isTrusted || !control.isConnected || hostSession !== record.data.session || control.disabled) return
      const { id, session, turn } = record.data
      control.disabled = true
      try {
        const payload = { action, id, session, turn }
        const reply = typeof globalThis.aiyoumoviePostChatCardAction === 'function'
          ? await globalThis.aiyoumoviePostChatCardAction(payload)
          : await window.webkit.messageHandlers.aiyoumovieChatCard.postMessage(payload)
        if (typeof reply === 'string' && record.data.id === id) {
          record.notice = reply
          update(record)
        }
      } catch {
        record.notice = text(record, '暂时无法连接剪辑器。', 'Could not reach the editor.')
        update(record)
      } finally {
        control.disabled = false
      }
    })
    return control
  }

  function update(record) {
    const { data } = record
    const stepCount = data.steps.length
    const expanded = record.shadow.querySelector('details')?.open ?? false
    const previous = record.shadow.querySelector('.activity')
    const offset = previous?.scrollTop ?? 0
    const follow = !previous || previous.scrollHeight - previous.clientHeight - offset < 12
    const article = element('article')
    article.setAttribute('aria-label', text(record, 'AIYOUMOVIE 剪辑计划', 'AIYOUMOVIE Edit Plan'))
    const header = element('header')
    header.append(element('h3', text(record, ...phases[data.phase])),
      element('small', text(record, `${stepCount} 步`, `${stepCount} ${stepCount === 1 ? 'step' : 'steps'}`)))
    article.append(header)
    if (data.goal) article.append(element('p', data.goal))
    if (data.message) article.append(element('p', data.message, 'message'))

    if (data.progress) {
      const { completed, total, activities } = data.progress
      if (total > 0) {
        const bar = element('progress')
        bar.max = total
        bar.value = completed
        bar.setAttribute('aria-label', text(record, '剪辑执行进度', 'Editing Progress'))
        article.append(bar, element('small', text(record, `${completed} / ${total} 个动作`, `${completed} / ${total} actions`)))
      }
      if (activities.length > 0) {
        const worker = element('ul', null, 'activity')
        worker.setAttribute('aria-label', text(record, '剪辑助手动态', 'Editing Activity'))
        worker.tabIndex = 0
        for (const activity of activities) worker.append(element('li', activity))
        article.append(worker)
      }
    }

    if (data.steps.length) {
      const disclosure = element('details')
      disclosure.open = expanded
      const steps = element('ol')
      for (const step of data.steps) steps.append(element('li', step))
      disclosure.append(element('summary', text(record, '查看计划步骤', 'View Plan Steps')), steps)
      article.append(disclosure)
    }

    if (record.notice) article.append(element('p', record.notice, 'message'))
    const footer = element('footer')
    switch (data.phase) {
    case 'awaiting_confirmation':
      footer.append(button(record, text(record, '取消', 'Cancel'), 'cancel'), button(record, text(record, '执行', 'Execute'), 'execute', true))
      break
    case 'interrupted':
      footer.append(button(record, text(record, '放弃草案', 'Discard Draft'), 'cancel'), button(record, text(record, '复制续排指令', 'Copy Resume Prompt'), 'resume', true))
      break
    case 'planning':
      footer.append(button(record, text(record, '取消规划', 'Cancel Planning'), 'cancel'))
      break
    case 'executing':
      footer.append(button(record, text(record, '停止执行', 'Stop Editing'), 'cancel'))
      break
    }
    if (footer.childElementCount) article.append(footer)
    record.shadow.replaceChildren(element('style', style), article)
    const worker = record.shadow.querySelector('.activity')
    if (worker) worker.scrollTop = follow ? worker.scrollHeight : offset
  }

  function place() {
    scheduled = false
    const turns = new Map()
    for (const content of document.querySelectorAll(selector)) {
      const flow = content.querySelector('[data-chat-flow]')
      if (!flow) continue
      for (const node of flow.querySelectorAll('[data-chat-turn]')) {
        // Folded tool groups have nested flows. Use the top-level visible turn row.
        if (node.closest('[data-chat-flow]') === flow && !node.closest('[hidden]')) {
          turns.set(`${content.dataset.conversationSession}:${node.dataset.chatTurn}`, node)
        }
      }
    }
    for (const record of cards.values()) {
      const key = `${record.data.session}:${record.data.turn}`
      const anchor = turns.get(key)
      if (!anchor) {
        record.host.remove()
      } else {
        if (anchor.nextElementSibling !== record.host) anchor.after(record.host)
        turns.set(key, record.host)
      }
    }
  }

  function schedule() {
    if (scheduled) return
    scheduled = true
    requestAnimationFrame(place)
  }

  globalThis.aiyoumovieRenderChatCards = (records, language) => {
    const retained = new Set()
    for (const data of records) {
      if (!/^[a-f0-9]{32}$/.test(data.id) || !data.session || !Number.isSafeInteger(data.turn)
          || !Object.hasOwn(phases, data.phase)) continue
      retained.add(data.id)
      const signature = JSON.stringify([language, data])
      let record = cards.get(data.id)
      if (record) {
        if (record.signature === signature) continue
        if (record.data.phase !== data.phase) record.notice = undefined
        Object.assign(record, { data, language, signature })
      } else {
        const host = element('section')
        host.dataset.aiyoumovieChatCard = data.id
        record = { host, shadow: host.attachShadow({ mode: 'closed' }), data, language, signature }
        cards.set(data.id, record)
      }
      update(record)
    }
    for (const [id, record] of cards) {
      if (retained.has(id)) continue
      record.host.remove()
      cards.delete(id)
    }
    schedule()
  }

  function observeConversation() {
    new MutationObserver(schedule).observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['data-conversation-session', 'data-chat-turn', 'hidden'],
    })
    schedule()
  }
  if (document.body) observeConversation()
  else document.addEventListener('DOMContentLoaded', observeConversation, { once: true })
})()
