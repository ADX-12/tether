// Stand-in for Firebase Auth and Realtime Database, for local checks only.
// Follows firebase.google.com/docs/reference/rest/database: put/patch/keep-alive events, 307 redirects, print=silent, 401.
// Usage: node relay-test-server.mjs [port]. Type "stats", "revoke", "cut" or "fail N" on stdin.
import http from 'node:http'
import readline from 'node:readline'
const port = +(process.argv[2] ?? 9000)
let tree = {}, tokens = new Set(), n = 0, failNext = 0
const stats = { writes: 0, bytes: 0, plain: 0, unauthorized: 0, redirects: 0 }
const streams = new Set()
const parts = p => p.split('/').filter(Boolean)
const get = p => parts(p).reduce((o, k) => (o && typeof o === 'object' ? o[k] : undefined), tree) ?? null
function set(p, v) {
  const ks = parts(p), last = ks.pop(), trail = []
  let o = tree
  for (const k of ks) { if (typeof o[k] !== 'object') { if (v === null) return; o[k] = {} } trail.push([o, k]); o = o[k] }
  if (v === null) { delete o[last]; for (const [q, k] of trail.reverse()) if (!Object.keys(q[k]).length) delete q[k] } else o[last] = v
}
const emit = (s, ev, data) => s.res.write(`event: ${ev}\ndata: ${JSON.stringify(data)}\n\n`)
function notify(ev, path, data) {
  for (const s of streams) {
    if (path === s.path || path.startsWith(s.path + '/')) emit(s, ev, { path: path.slice(s.path.length) || '/', data })
    else if (s.path.startsWith(path + '/')) emit(s, 'put', { path: '/', data: get(s.path) }) // an ancestor changed
  }
}
http.createServer((req, res) => {
  const u = new URL(req.url, `http://127.0.0.1:${port}`), chunks = []
  req.on('data', c => chunks.push(c)).on('end', () => {
    const body = Buffer.concat(chunks).toString()
    const json = (code, o) => { res.writeHead(code, { 'Content-Type': 'application/json' }); res.end(JSON.stringify(o)) }
    if (u.pathname === '/identity/v1/accounts:signInWithPassword') {
      const b = JSON.parse(body)
      return b.password === 'right' ? json(200, { localId: 'user1', refreshToken: 'refresh1', idToken: 'x' }) : json(400, { error: { message: 'INVALID_LOGIN_CREDENTIALS' } })
    }
    if (u.pathname === '/token/v1/token') {
      if (JSON.parse(body).refresh_token !== 'refresh1') return json(400, { error: { message: 'INVALID_REFRESH_TOKEN' } })
      const t = `id${++n}`; tokens.add(t); return json(200, { id_token: t, expires_in: '3600' })
    }
    const path = decodeURIComponent(u.pathname).replace(/\.json$/, '')
    if (!tokens.has(u.searchParams.get('auth')) || !path.startsWith('/relay/user1/')) { stats.unauthorized++; return json(401, { error: 'Permission denied' }) }
    const method = req.headers['x-http-method-override'] ?? req.method
    if (method === 'GET' && req.headers.accept === 'text/event-stream') {
      if (!u.searchParams.has('r')) { stats.redirects++; u.searchParams.set('r', 1); res.writeHead(307, { Location: u.href }); return res.end() }
      res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' })
      const s = { res, path }; streams.add(s); req.socket.on('close', () => streams.delete(s))
      return emit(s, 'put', { path: '/', data: get(path) })
    }
    if (failNext > 0) { failNext--; return json(503, { error: 'try later' }) }
    stats.writes++; stats.bytes += body.length
    // Counts anything readable: test clips and files contain MARKER, and every protocol message contains "t":
    if ([body, Buffer.from(body, 'base64').toString('latin1')].some(x => x.includes('MARKER') || x.includes('"t":'))) stats.plain++
    if (method === 'PUT') { const v = JSON.parse(body); set(path, v); notify('put', path, v) }
    else if (method === 'PATCH') { const v = JSON.parse(body); for (const k in v) set(`${path}/${k}`, v[k]); notify('patch', path, v) }
    else if (method === 'DELETE') { set(path, null); notify('put', path, null) }
    else return json(200, get(path))
    if (u.searchParams.get('print') === 'silent') { res.writeHead(204); return res.end() }
    json(200, null)
  })
}).listen(port, '127.0.0.1', () => console.log('ready'))
setInterval(() => streams.forEach(s => s.res.write('event: keep-alive\ndata: null\n\n')), 30000)
readline.createInterface({ input: process.stdin }).on('line', l => {
  if (l === 'stats') console.log(JSON.stringify({ ...stats, streams: streams.size, left: JSON.stringify(tree).length, tree: JSON.stringify(tree).slice(0, 120) }))
  if (l === 'revoke') { tokens.clear(); streams.forEach(s => { s.res.write('event: auth_revoked\ndata: "credential is no longer valid"\n\n'); s.res.end() }) }
  if (l === 'cut') streams.forEach(s => s.res.destroy())
  if (l.startsWith('fail ')) failNext = +l.slice(5)
})
