'use strict'
const { contextBridge, ipcRenderer } = require('electron')
const events = new Set(['project', 'execution', 'gesture', 'exportProgress', 'agentError', 'agentSetup', 'agentPlans', 'speechProgress', 'activation', 'applicationUpdate'])
contextBridge.exposeInMainWorld('movie', {
  call: (method, args) => ipcRenderer.invoke('movie:invoke', method, args),
  on: (name, callback) => {
    if (events.has(name) && typeof callback === 'function') ipcRenderer.on('movie:' + name, (_, data) => callback(data))
  }
})
