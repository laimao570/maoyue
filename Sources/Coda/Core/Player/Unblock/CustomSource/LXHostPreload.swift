import Foundation

/// The JavaScript half of the LX Music 2.0 user-API host. It runs before an
/// imported script and installs `globalThis.lx` (`EVENT_NAMES`, `request`,
/// `on`, `send`, `utils`), forwarding everything that needs the network or
/// native crypto to `LXScriptRuntime` through a keyed bridge.
///
/// Written for Coda after the protocol LX Music defines for custom sources
/// (lyswhut/lx-music-mobile, Apache-2.0); no upstream code is copied.
enum LXHostPreload {
    static let script = #"""
'use strict'
globalThis.__coda_setup__ = (key, scriptInfo) => {
  delete globalThis.__coda_setup__
  const host = globalThis.__coda_host__
  delete globalThis.__coda_host__

  const send = (action, data) => host.call(key, action, JSON.stringify(data === undefined ? null : data))
  const MAX_TEXT = 4 * 1024 * 1024
  const checked = (text) => {
    if (typeof text === 'string' && text.length > MAX_TEXT) throw new Error('Input too long')
    return text
  }

  // UTF-8 and Base64, in plain JavaScript: JavaScriptCore has no TextEncoder or atob.
  const utf8Encode = (text) => {
    const bytes = []
    for (let i = 0; i < text.length; i++) {
      let code = text.charCodeAt(i)
      if (code >= 0xd800 && code < 0xdc00 && i + 1 < text.length) {
        const next = text.charCodeAt(i + 1)
        if (next >= 0xdc00 && next < 0xe000) {
          code = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00)
          i++
        }
      }
      if (code < 0x80) bytes.push(code)
      else if (code < 0x800) bytes.push(0xc0 | (code >> 6), 0x80 | (code & 63))
      else if (code < 0x10000) bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63))
      else bytes.push(0xf0 | (code >> 18), 0x80 | ((code >> 12) & 63), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63))
    }
    return bytes
  }
  const utf8Decode = (bytes) => {
    let out = ''
    for (let i = 0; i < bytes.length;) {
      const b = bytes[i]
      let code
      if (b < 0x80) { code = b; i += 1 }
      else if (b >= 0xf0) { code = ((b & 7) << 18) | ((bytes[i + 1] & 63) << 12) | ((bytes[i + 2] & 63) << 6) | (bytes[i + 3] & 63); i += 4 }
      else if (b >= 0xe0) { code = ((b & 15) << 12) | ((bytes[i + 1] & 63) << 6) | (bytes[i + 2] & 63); i += 3 }
      else if (b >= 0xc0) { code = ((b & 31) << 6) | (bytes[i + 1] & 63); i += 2 }
      else { code = 0xfffd; i += 1 }
      out += String.fromCodePoint(code)
    }
    return out
  }
  const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
  const b64Encode = (bytes) => {
    let out = ''
    for (let i = 0; i < bytes.length; i += 3) {
      const n = (bytes[i] << 16) | ((bytes[i + 1] || 0) << 8) | (bytes[i + 2] || 0)
      out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63]
      out += i + 1 < bytes.length ? B64[(n >> 6) & 63] : '='
      out += i + 2 < bytes.length ? B64[n & 63] : '='
    }
    return out
  }
  const b64Decode = (text) => {
    const clean = String(text).replace(/[^A-Za-z0-9+/_-]/g, '').replace(/-/g, '+').replace(/_/g, '/')
    const bytes = []
    let buffer = 0
    let bits = 0
    for (const ch of clean) {
      buffer = (buffer << 6) | B64.indexOf(ch)
      bits += 6
      if (bits >= 8) {
        bits -= 8
        bytes.push((buffer >> bits) & 0xff)
      }
    }
    return new Uint8Array(bytes)
  }
  const toBytes = (data) => {
    if (typeof data === 'string') return utf8Encode(data)
    if (Array.isArray(data) || ArrayBuffer.isView(data)) return Array.from(data)
    if (data instanceof ArrayBuffer) return Array.from(new Uint8Array(data))
    throw new Error('Unsupported data type: ' + typeof data)
  }

  // Timers run on the native queue.
  const timers = new Map()
  let timerSeq = 1
  const setTimeout_ = (callback, delay = 0, ...args) => {
    if (typeof callback !== 'function') throw new Error('callback required a function')
    const id = timerSeq++
    timers.set(id, { callback, args, repeat: 0 })
    host.setTimeout(key, id, Math.max(0, Number(delay) || 0))
    return id
  }
  const setInterval_ = (callback, delay = 0, ...args) => {
    if (typeof callback !== 'function') throw new Error('callback required a function')
    const id = timerSeq++
    const interval = Math.max(10, Number(delay) || 0)
    timers.set(id, { callback, args, repeat: interval })
    host.setTimeout(key, id, interval)
    return id
  }
  const clearTimer = (id) => { timers.delete(id) }
  const fireTimer = (id) => {
    const timer = timers.get(id)
    if (!timer) return
    if (timer.repeat) host.setTimeout(key, id, timer.repeat)
    else timers.delete(id)
    timer.callback(...timer.args)
  }

  // HTTP, performed by the host.
  const pendingRequests = new Map()
  let requestSeq = 1
  const request = (url, options, callback) => {
    if (typeof options === 'function') { callback = options; options = {} }
    const { method = 'get', timeout, headers, body, form, formData, binary } = options || {}
    const id = String(requestSeq++)
    pendingRequests.set(id, callback)
    send('request', {
      id,
      url: String(url),
      method: String(method).toUpperCase(),
      timeout: typeof timeout === 'number' && timeout > 0 ? timeout : 0,
      headers: headers || {},
      body: body === undefined ? null : body,
      form: form || null,
      formData: formData || null,
      binary: binary === true,
    })
    return () => {
      if (pendingRequests.delete(id)) send('cancel', { id })
    }
  }
  const handleResponse = ({ id, error, response }) => {
    const callback = pendingRequests.get(id)
    if (!pendingRequests.delete(id) || typeof callback !== 'function') return
    if (error) return callback(new Error(error), null, null)
    if (response.bodyBase64 != null) {
      response.body = b64Decode(response.bodyBase64)
      delete response.bodyBase64
    } else if (typeof response.body === 'string') {
      // The host already parses plain JSON objects/arrays; a body
      // that still arrives as a string may be BOM-prefixed or
      // double-encoded JSON text. Try to parse it (twice at most,
      // for the double-encoded shape) and only accept an object or
      // array result, so plain-text bodies (lyrics, numbers) stay
      // exactly the string the server sent.
      let body = response.body
      for (let attempt = 0; attempt < 2 && typeof body === 'string'; attempt++) {
        const trimmed = body.trim()
        if (!trimmed.startsWith('{') && !trimmed.startsWith('[') && !trimmed.startsWith('"')) break
        try { body = JSON.parse(trimmed) } catch { break }
      }
      if (body !== null && typeof body === 'object') response.body = body
    }
    callback(null, response, response.body)
  }

  // Events.
  const EVENT_NAMES = { request: 'request', inited: 'inited', updateAlert: 'updateAlert' }
  // qs is Qishui; some scripts declare it under the qsvip alias,
  // which is normalised to qs for the host (the handler still sees
  // the name the script itself declared, see declaredSourceNames).
  const PLATFORMS = ['kw', 'kg', 'tx', 'wy', 'mg', 'qs']
  const PLATFORM_ALIASES = { qsvip: 'qs' }
  const declaredSourceNames = {}
  let requestHandler = null
  let isInited = false
  let isAlerted = false

  const handleInited = (info) => {
    const sources = {}
    const declared = (info && info.sources) || {}
    for (const platform of PLATFORMS) {
      const alias = Object.keys(PLATFORM_ALIASES).find(name => PLATFORM_ALIASES[name] === platform)
      const own = declared[platform]
      const aliased = alias ? declared[alias] : null
      const usable = (source) => source && source.type === 'music'
      if (!usable(own) && !usable(aliased)) continue
      const strings = (value) => Array.isArray(value) ? value.filter(item => typeof item === 'string') : []
      const merged = (key) => [...new Set([
        ...(usable(own) ? strings(own[key]) : []),
        ...(usable(aliased) ? strings(aliased[key]) : []),
      ])]
      sources[platform] = {
        name: typeof (own && own.name) === 'string' && own.name ? own.name
          : typeof (aliased && aliased.name) === 'string' ? aliased.name : '',
        actions: merged('actions'),
        qualitys: merged('qualitys'),
      }
      // A script that only declared the alias switches on that name
      // in its handler, so calls for the canonical platform are
      // delivered under the declared name.
      if (!usable(own) && usable(aliased)) declaredSourceNames[platform] = alias
    }
    send('inited', { sources })
  }

  // Scripts in the wild return more than a bare URL string: an
  // object carrying url / playUrl / music_url, optionally wrapped
  // in data (which may itself be the string or another object).
  // Encryption markers (ekey for QQ, spade_a for Qishui) ride along
  // untouched: the host passes the marker through and decides, it
  // never treats an encrypted address as a plain stream.
  const extractMusicURL = (result, depth = 0) => {
    if (typeof result === 'string') return { url: result }
    if (!result || typeof result !== 'object' || depth > 3) return null
    const markers = {}
    for (const key of ['ekey', 'spade_a', 'spadeA']) {
      const value = result[key]
      if (typeof value === 'string' && value) {
        markers[key === 'spadeA' ? 'spade_a' : key] = value.slice(0, 32768)
      }
    }
    for (const key of ['url', 'playUrl', 'music_url']) {
      if (typeof result[key] === 'string' && result[key]) {
        const nested = extractMusicURL(result.data, depth + 1)
        return { ...(nested || {}), ...markers, url: result[key] }
      }
    }
    const nested = extractMusicURL(result.data, depth + 1)
    if (nested) return { ...markers, ...nested }
    // Markers without an address (e.g. { url, data: { ekey } }):
    // keep them so the caller above can attach them to its URL.
    return Object.keys(markers).length ? markers : null
  }

  const handleCall = ({ id, source, action, info }) => {
    const fail = (err) => send('reply', { id, ok: false, error: String((err && err.message) || err || 'failed').slice(0, 300) })
    if (!requestHandler) return fail('The script did not register a request handler')
    try {
      const declaredSource = declaredSourceNames[source] || source
      Promise.resolve(requestHandler.call(globalThis.lx, { source: declaredSource, action, info })).then(result => {
        if (action !== 'musicUrl') throw new Error('Unsupported action')
        const extracted = extractMusicURL(result)
        if (!extracted || typeof extracted.url !== 'string' || extracted.url.length > 4096 || !/^https?:/i.test(extracted.url)) {
          throw new Error('Invalid music URL')
        }
        send('reply', { id, ok: true, ...extracted })
      }).catch(fail)
    } catch (err) {
      fail(err)
    }
  }

  // Browser-ish globals desktop LX scripts may assume (its host is a
  // Chromium page; MusicFree likewise provides URL/fetch). JavaScriptCore
  // and QuickJS provide none of these, so scripts using them died at
  // init on mobile hosts. Only safe, network-free ones are filled in:
  // no window/document/fetch, so feature detection still sees mobile.
  if (typeof globalThis.atob !== 'function') {
    globalThis.atob = (text) => Array.from(b64Decode(String(text)), byte => String.fromCharCode(byte)).join('')
  }
  if (typeof globalThis.btoa !== 'function') {
    globalThis.btoa = (text) => b64Encode(Array.from(String(text), ch => ch.charCodeAt(0) & 0xff))
  }
  if (typeof globalThis.TextEncoder !== 'function') {
    globalThis.TextEncoder = class {
      get encoding() { return 'utf-8' }
      encode(text = '') { return new Uint8Array(utf8Encode(String(text))) }
    }
  }
  if (typeof globalThis.TextDecoder !== 'function') {
    globalThis.TextDecoder = class {
      get encoding() { return 'utf-8' }
      decode(input) { return input == null ? '' : utf8Decode(toBytes(input)) }
    }
  }
  if (typeof globalThis.URLSearchParams !== 'function') {
    globalThis.URLSearchParams = class {
      constructor(init = '') {
        this._pairs = []
        if (typeof init === 'string') {
          for (const part of init.replace(/^\?/, '').split('&')) {
            if (!part) continue
            const eq = part.indexOf('=')
            const decode = (s) => decodeURIComponent(s.replace(/\+/g, ' '))
            this._pairs.push(eq < 0 ? [decode(part), ''] : [decode(part.slice(0, eq)), decode(part.slice(eq + 1))])
          }
        } else if (init && typeof init === 'object') {
          for (const [k, v] of Object.entries(init)) this._pairs.push([String(k), String(v)])
        }
      }
      get(name) { const hit = this._pairs.find(([k]) => k === name); return hit ? hit[1] : null }
      getAll(name) { return this._pairs.filter(([k]) => k === name).map(([, v]) => v) }
      has(name) { return this._pairs.some(([k]) => k === name) }
      set(name, value) { this.delete(name); this._pairs.push([String(name), String(value)]) }
      append(name, value) { this._pairs.push([String(name), String(value)]) }
      delete(name) { this._pairs = this._pairs.filter(([k]) => k !== name) }
      toString() {
        return this._pairs.map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&')
      }
      *entries() { yield* this._pairs }
      *keys() { for (const [k] of this._pairs) yield k }
      *values() { for (const [, v] of this._pairs) yield v }
      [Symbol.iterator]() { return this.entries() }
    }
  }
  if (typeof globalThis.URL !== 'function') {
    globalThis.URL = class {
      constructor(url, base) {
        let text = String(url)
        if (base != null && !/^[a-z][a-z0-9+.-]*:/i.test(text)) {
          const b = new globalThis.URL(String(base))
          text = text.startsWith('//') ? b.protocol + text
            : text.startsWith('/') ? b.origin + text
            : b.origin + b.pathname.replace(/[^/]*$/, '') + text
        }
        const match = /^([a-z][a-z0-9+.-]*:)(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#[\s\S]*)?$/i.exec(text)
        if (!match) throw new TypeError('Invalid URL: ' + text)
        this.protocol = match[1].toLowerCase()
        const authority = match[2] || ''
        const at = authority.lastIndexOf('@')
        this.username = at < 0 ? '' : authority.slice(0, at)
        this.password = ''
        const hostPort = at < 0 ? authority : authority.slice(at + 1)
        const colon = hostPort.lastIndexOf(':')
        this.hostname = (colon < 0 ? hostPort : hostPort.slice(0, colon)).toLowerCase()
        this.port = colon < 0 ? '' : hostPort.slice(colon + 1)
        this.host = this.port ? this.hostname + ':' + this.port : this.hostname
        this.pathname = match[3] || (authority ? '/' : '')
        this.search = match[4] || ''
        this.hash = match[5] || ''
        this.origin = authority ? this.protocol + '//' + this.host : 'null'
        this.searchParams = new globalThis.URLSearchParams(this.search)
      }
      get href() {
        const query = this.searchParams.toString()
        return this.protocol + (this.host ? '//' + this.host : '')
          + this.pathname + (query ? '?' + query : '') + this.hash
      }
      toString() { return this.href }
      toJSON() { return this.href }
    }
  }

  const utils = {
    zlib: {
      inflate(buffer) {
        return Promise.resolve().then(() => {
          const result = host.inflate(b64Encode(toBytes(buffer)))
          if (result == null) throw new Error('zlib inflate failed')
          return b64Decode(result)
        })
      },
      deflate(buffer) {
        return Promise.resolve().then(() => {
          const result = host.deflate(b64Encode(toBytes(buffer)))
          if (result == null) throw new Error('zlib deflate failed')
          return b64Decode(result)
        })
      },
    },
    crypto: {
      md5(text) {
        if (typeof text !== 'string') throw new Error('param required a string')
        return host.md5(checked(text))
      },
      randomBytes(size) {
        const bytes = new Uint8Array(size)
        for (let i = 0; i < size; i++) bytes[i] = Math.floor(Math.random() * 256)
        return bytes
      },
      aesEncrypt(buffer, mode, keyBytes, iv) {
        const result = host.aesEncrypt(b64Encode(toBytes(buffer)), b64Encode(toBytes(keyBytes)),
                                       iv == null ? '' : b64Encode(toBytes(iv)), String(mode))
        if (result == null) throw new Error('aesEncrypt failed')
        return b64Decode(result)
      },
      rsaEncrypt(buffer, publicKey) {
        if (typeof publicKey !== 'string') throw new Error('Invalid RSA key')
        const result = host.rsaEncrypt(b64Encode(toBytes(buffer)), publicKey)
        if (result == null) throw new Error('rsaEncrypt failed')
        return b64Decode(result)
      },
    },
    buffer: {
      from(input, encoding) {
        if (typeof input === 'string') {
          switch (encoding) {
            case 'base64': return b64Decode(input)
            case 'hex': return new Uint8Array((input.match(/.{1,2}/g) || []).map(byte => parseInt(byte, 16)))
            case 'binary':
            case 'latin1': return new Uint8Array(Array.from(input, ch => ch.charCodeAt(0) & 0xff))
            default: return new Uint8Array(utf8Encode(input))
          }
        }
        if (Array.isArray(input) || ArrayBuffer.isView(input)) return new Uint8Array(input)
        if (input instanceof ArrayBuffer) return new Uint8Array(input)
        throw new Error('Unsupported input type')
      },
      bufToString(buf, format) {
        const bytes = toBytes(buf)
        switch (format) {
          case 'hex': return bytes.map(byte => byte.toString(16).padStart(2, '0')).join('')
          case 'base64': return b64Encode(bytes)
          case 'binary':
          case 'latin1': return bytes.map(byte => String.fromCharCode(byte)).join('')
          default: return utf8Decode(bytes)
        }
      },
    },
  }

  const lx = {
    EVENT_NAMES,
    request,
    send(eventName, data) {
      return new Promise((resolve, reject) => {
        switch (eventName) {
          case EVENT_NAMES.inited:
            if (isInited) return reject(new Error('Script is inited'))
            isInited = true
            handleInited(data)
            return resolve()
          case EVENT_NAMES.updateAlert:
            if (isAlerted) return reject(new Error('The update alert can only be called once.'))
            isAlerted = true
            if (!data || typeof data.log !== 'string') return reject(new Error('log is required.'))
            send('updateAlert', {
              log: data.log.slice(0, 1024),
              updateUrl: typeof data.updateUrl === 'string' && /^https?:\/\//i.test(data.updateUrl) ? data.updateUrl.slice(0, 1024) : null,
            })
            return resolve()
          default:
            return reject(new Error('The event is not supported: ' + eventName))
        }
      })
    },
    on(eventName, handler) {
      if (eventName !== EVENT_NAMES.request) return Promise.reject(new Error('The event is not supported: ' + eventName))
      requestHandler = handler
      return Promise.resolve()
    },
    utils,
    currentScriptInfo: scriptInfo,
    version: '2.0.0',
    env: 'mobile',
  }
  const deepFreeze = (value) => {
    if (value == null || (typeof value !== 'object' && typeof value !== 'function') || Object.isFrozen(value)) return
    Object.freeze(value)
    for (const child of Object.values(value)) deepFreeze(child)
  }
  deepFreeze(lx)
  Object.defineProperty(globalThis, 'lx', { value: lx, writable: false, configurable: false, enumerable: true })
  globalThis.setTimeout = setTimeout_
  globalThis.clearTimeout = clearTimer
  globalThis.setInterval = setInterval_
  globalThis.clearInterval = clearTimer

  Object.defineProperty(globalThis, '__coda_native__', {
    enumerable: false,
    configurable: false,
    writable: false,
    value: (callerKey, action, payload) => {
      if (callerKey !== key) return
      const data = payload == null ? null : JSON.parse(payload)
      switch (action) {
        case 'timer': return fireTimer(data)
        case 'response': return handleResponse(data)
        case 'call': return handleCall(data)
      }
    },
  })
}
"""#
}
