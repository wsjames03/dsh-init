/**
 * DSH auth gateway - web login page + cookie session instead of HTTP Basic Auth.
 *
 * browser --HTTPS--> Caddy(443) --HTTP--> this gateway(3081) --HTTP/WS--> dsh(3080)
 *
 * Design notes:
 *  - Unauthenticated requests receive an HTML login page (a normal form, so
 *    browsers can save and autofill the password).
 *  - On success an HttpOnly + Secure cookie is issued; users are not asked again.
 *  - Transparent proxy: preserves the Host header (dsh's authority fence depends
 *    on it) and forwards WebSocket upgrades.
 *  - No origin exemption: a gateway fronted by Caddy always sees 127.0.0.1 as
 *    the peer, so source-address checks cannot distinguish real clients.
 *
 * Credentials are read from the environment so this file holds no secret:
 *   DSH_AUTH_USER    (default: alice)
 *   DSH_AUTH_PASS    (required; without it every login is rejected)
 *   DSH_GATEWAY_PORT (default: 3081)
 *   DSH_UPSTREAM_PORT(default: 3080)
 */
'use strict'

const http = require('node:http')
const crypto = require('node:crypto')
const net = require('node:net')

// ---------------- Configuration ----------------
const LISTEN_PORT = Number(process.env.DSH_GATEWAY_PORT || 3081)
const UPSTREAM_HOST = '127.0.0.1'
const UPSTREAM_PORT = Number(process.env.DSH_UPSTREAM_PORT || 3080)

const AUTH_USER = process.env.DSH_AUTH_USER || 'alice'
const AUTH_PASS = process.env.DSH_AUTH_PASS || ''

if (!AUTH_PASS) {
  console.warn('[gateway] DSH_AUTH_PASS is not set; every login will be rejected.')
}

const COOKIE_NAME = 'dsh_auth'
const SESSION_TTL_MS = 7 * 24 * 60 * 60 * 1000 // 7 days

// ---------------- Session store ----------------
const sessions = new Map()

function timingSafeEqualStr(a, b) {
  const ba = Buffer.from(String(a))
  const bb = Buffer.from(String(b))
  if (ba.length !== bb.length) return false
  return crypto.timingSafeEqual(ba, bb)
}

function issueSession() {
  const token = crypto.randomBytes(32).toString('base64url')
  sessions.set(token, Date.now() + SESSION_TTL_MS)
  return token
}

function validSession(token) {
  if (!token) return false
  const exp = sessions.get(token)
  if (exp === undefined) return false
  if (Date.now() > exp) {
    sessions.delete(token)
    return false
  }
  return true
}

function parseCookies(header) {
  const out = {}
  if (!header) return out
  for (const part of header.split(';')) {
    const i = part.indexOf('=')
    if (i < 0) continue
    out[part.slice(0, i).trim()] = decodeURIComponent(part.slice(i + 1).trim())
  }
  return out
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ))
}

// ---------------- Login page ----------------
function loginPage({ error = '', next = '/' } = {}) {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>DSH Login</title>
<style>
  :root { color-scheme: dark }
  * { box-sizing: border-box }
  body {
    margin: 0; min-height: 100vh; display: grid; place-items: center;
    background: #0f1115; color: #e6e8eb;
    font: 15px/1.5 system-ui, -apple-system, "Segoe UI", sans-serif;
  }
  form {
    width: min(92vw, 360px); padding: 32px 28px;
    background: #171a21; border: 1px solid #262b36; border-radius: 14px;
  }
  h1 { margin: 0 0 6px; font-size: 20px; font-weight: 600 }
  p.sub { margin: 0 0 22px; color: #8b93a1; font-size: 13px }
  label { display: block; margin-bottom: 14px }
  label span { display: block; margin-bottom: 6px; font-size: 13px; color: #a7aeba }
  input {
    width: 100%; padding: 10px 12px; border-radius: 8px;
    border: 1px solid #2c3341; background: #0f1115; color: #e6e8eb;
    font: inherit; outline: none;
  }
  input:focus { border-color: #3b82f6; box-shadow: 0 0 0 3px #3b82f626 }
  button {
    width: 100%; margin-top: 6px; padding: 11px;
    border: 0; border-radius: 8px; cursor: pointer;
    background: #3b82f6; color: #fff; font: inherit; font-weight: 600;
  }
  button:hover { background: #2f6fd8 }
  .err {
    margin-bottom: 16px; padding: 9px 12px; border-radius: 8px;
    background: #3b1d1d; border: 1px solid #5a2a2a; color: #f2a6a6; font-size: 13px;
  }
</style>
</head>
<body>
<form method="POST" action="/__dsh_login">
  <h1>DSH</h1>
  <p class="sub">Sign in to continue</p>
  ${error ? `<div class="err">${escapeHtml(error)}</div>` : ''}
  <input type="hidden" name="next" value="${escapeHtml(next)}">
  <label>
    <span>Username</span>
    <input name="username" autocomplete="username" required autofocus>
  </label>
  <label>
    <span>Password</span>
    <input name="password" type="password" autocomplete="current-password" required>
  </label>
  <button type="submit">Sign in</button>
</form>
</body>
</html>`
}

function readBody(req, limit = 16 * 1024) {
  return new Promise((resolve, reject) => {
    let size = 0
    const chunks = []
    req.on('data', (c) => {
      size += c.length
      if (size > limit) {
        reject(new Error('body too large'))
        req.destroy()
        return
      }
      chunks.push(c)
    })
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')))
    req.on('error', reject)
  })
}

function send(res, status, body, headers = {}) {
  res.writeHead(status, {
    'content-type': 'text/html; charset=utf-8',
    'content-length': Buffer.byteLength(body),
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...headers,
  })
  res.end(body)
}

// ---------------- Proxying ----------------
function proxyHttp(req, res) {
  const upstream = http.request(
    {
      host: UPSTREAM_HOST,
      port: UPSTREAM_PORT,
      method: req.method,
      path: req.url,
      headers: { ...req.headers, host: req.headers.host },
    },
    (up) => {
      const headers = { ...up.headers }
      delete headers.connection
      res.writeHead(up.statusCode || 502, headers)
      up.pipe(res)
    },
  )

  upstream.on('error', (err) => {
    console.error('[gateway] upstream error:', err.message)
    if (!res.headersSent) send(res, 502, '<h1>502 Bad Gateway</h1><p>Backend dsh is not responding.</p>')
    else res.end()
  })

  req.pipe(upstream)
}

function proxyWebSocket(req, socket, head) {
  const upstream = net.connect(UPSTREAM_PORT, UPSTREAM_HOST, () => {
    const lines = [`${req.method} ${req.url} HTTP/1.1`]
    for (let i = 0; i < req.rawHeaders.length; i += 2) {
      lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`)
    }
    upstream.write(lines.join('\r\n') + '\r\n\r\n')
    if (head && head.length) upstream.write(head)
    upstream.pipe(socket)
    socket.pipe(upstream)
  })

  upstream.on('error', (err) => {
    console.error('[gateway] ws upstream error:', err.message)
    socket.destroy()
  })
  socket.on('error', () => upstream.destroy())
}

// ---------------- Server ----------------
const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`)

  if (url.pathname === '/__dsh_health') {
    res.writeHead(200, { 'content-type': 'text/plain' })
    res.end('ok')
    return
  }

  // Login form submission
  if (url.pathname === '/__dsh_login' && req.method === 'POST') {
    let body
    try {
      body = await readBody(req)
    } catch {
      send(res, 413, '<h1>Request too large</h1>')
      return
    }
    const params = new URLSearchParams(body)
    const username = params.get('username') || ''
    const password = params.get('password') || ''
    const next = params.get('next') || '/'
    // Only allow same-site relative redirects
    const safeNext = next.startsWith('/') && !next.startsWith('//') ? next : '/'

    if (username === AUTH_USER && AUTH_PASS && timingSafeEqualStr(password, AUTH_PASS)) {
      const token = issueSession()
      const cookie = `${COOKIE_NAME}=${token}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=${Math.floor(SESSION_TTL_MS / 1000)}`
      console.log(`[gateway] login ok user=${username} from=${req.socket.remoteAddress}`)
      res.writeHead(303, { location: safeNext, 'set-cookie': cookie, 'cache-control': 'no-store' })
      res.end()
      return
    }

    console.warn(`[gateway] login failed user=${username} from=${req.socket.remoteAddress}`)
    send(res, 401, loginPage({ error: 'Incorrect username or password', next: safeNext }))
    return
  }

  // All requests require a valid session cookie
  const cookies = parseCookies(req.headers.cookie)
  if (validSession(cookies[COOKIE_NAME])) {
    proxyHttp(req, res)
    return
  }

  const wantsHtml = (req.headers.accept || '').includes('text/html')
  if (req.method === 'GET' && wantsHtml) {
    send(res, 200, loginPage({ next: req.url || '/' }))
  } else {
    res.writeHead(401, { 'content-type': 'application/json', 'cache-control': 'no-store' })
    res.end(JSON.stringify({ error: 'unauthenticated' }))
  }
})

// WebSocket upgrade requires the same session cookie
server.on('upgrade', (req, socket, head) => {
  const cookies = parseCookies(req.headers.cookie)
  if (validSession(cookies[COOKIE_NAME])) {
    proxyWebSocket(req, socket, head)
    return
  }
  socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n')
  socket.destroy()
})

// Drop expired sessions periodically
setInterval(() => {
  const now = Date.now()
  for (const [token, exp] of sessions) {
    if (now > exp) sessions.delete(token)
  }
}, 10 * 60 * 1000).unref()

server.listen(LISTEN_PORT, '127.0.0.1', () => {
  console.log(`[gateway] listening on 127.0.0.1:${LISTEN_PORT} -> ${UPSTREAM_HOST}:${UPSTREAM_PORT}`)
  console.log(`[gateway] user: ${AUTH_USER}`)
  if (!AUTH_PASS) console.warn('[gateway] password not configured; logins will fail')
})
