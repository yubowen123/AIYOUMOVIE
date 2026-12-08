'use strict'

// The shared Conversation card renderer follows this adapter in the packaged preload.
// Both halves run in Electron's isolated world. No API is exposed to the DSH page.
const { ipcRenderer } = require('electron')

if (location.protocol === 'http:' && location.hostname === '127.0.0.1' && location.port) {
  globalThis.aiyoumoviePostChatCardAction = payload => ipcRenderer.invoke('movie:cardAction', payload)
  ipcRenderer.on('movie:cards', (_event, cards, language) => {
    globalThis.aiyoumovieRenderChatCards?.(cards, language)
  })
}
