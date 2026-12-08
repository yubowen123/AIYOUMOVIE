'use strict'

const { randomUUID } = require('node:crypto')
const fs = require('node:fs/promises')

const valid = value => typeof value === 'string' && /^[\x21-\x7e]{1,512}$/.test(value)
const keyError = code => Object.assign(new Error(code), { code })

function createDeepSeekKeyStore(file, safeStorage) {
  function requireEncryption() {
    if (!safeStorage.isEncryptionAvailable() ||
        (process.platform === 'linux' && safeStorage.getSelectedStorageBackend() === 'basic_text')) {
      throw keyError('KEY_STORAGE_FAILED')
    }
  }

  async function read() {
    try {
      const info = await fs.lstat(file)
      requireEncryption()
      if (!info.isFile() || info.size > 8192) throw keyError('KEY_STORAGE_FAILED')
      const value = safeStorage.decryptString(await fs.readFile(file))
      if (!valid(value)) throw keyError('KEY_STORAGE_FAILED')
      return value
    } catch (error) {
      if (error.code === 'ENOENT') return undefined
      throw keyError('KEY_STORAGE_FAILED')
    }
  }

  async function save(input) {
    const value = typeof input === 'string' && input.length <= 1024 ? input.trim() : ''
    if (!valid(value)) throw keyError('KEY_INVALID')
    const temporary = file + '.' + randomUUID()
    try {
      requireEncryption()
      const encrypted = safeStorage.encryptString(value)
      await fs.writeFile(temporary, encrypted, { flag:'wx', mode:0o600 })
      await fs.rename(temporary, file)
    } catch { throw keyError('KEY_STORAGE_FAILED') }
    finally { await fs.rm(temporary, { force:true }).catch(() => {}) }
  }

  async function remove() {
    try { await fs.rm(file, { force:true }) }
    catch { throw keyError('KEY_STORAGE_FAILED') }
  }

  async function status() {
    try { return await read() === undefined ? 'missing' : 'saved' }
    catch { return 'unavailable' }
  }

  return { read, save, remove, status }
}

module.exports = { createDeepSeekKeyStore }
