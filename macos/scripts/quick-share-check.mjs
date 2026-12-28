// Plays the phone's side of Quick Share against `tether-check quickshare`, with its own message encoding and Node's crypto.
// It follows the published formats, but it is not Google's implementation. Usage: node quick-share-check.mjs <tether-check>
import crypto from 'node:crypto'; import net from 'node:net'; import fs from 'node:fs'; import os from 'node:os'; import path from 'node:path'
import { spawn } from 'node:child_process'
const bin = process.argv[2], dir = fs.mkdtempSync(path.join(process.env.QS_DIR || os.tmpdir(), 'qs-')), sleep = ms => new Promise(r => setTimeout(r, ms))
const tmpBefore = () => fs.readdirSync(os.tmpdir()).filter(f => f.startsWith('quickshare-')).length
let fails = 0; const check = (n, ok, extra = '') => { console.log(`  ${ok ? 'ok  ' : 'FAIL'} ${n}${ok ? '' : ' ' + extra}`); if (!ok) fails++ }

const vi = n => { n = BigInt.asUintN(64, BigInt(n)); const o = []; while (n > 127n) { o.push(Number(n & 127n) | 128); n >>= 7n } o.push(Number(n)); return Buffer.from(o) }
const P = o => Buffer.concat(Object.entries(o).flatMap(([f, v]) => (Array.isArray(v) ? v : [v]).map(x => {
  if (typeof x === 'number' || typeof x === 'bigint') return Buffer.concat([vi(+f << 3), vi(x)])
  const b = Buffer.from(x); return Buffer.concat([vi(+f << 3 | 2), vi(b.length), b]) })))
const D = b => { const o = {}; let i = 0; const v = () => { let r = 0n, s = 0n; for (;;) { const x = b[i++]; r |= BigInt(x & 127) << s; if (x < 128) return r; s += 7n } }
  while (i < b.length) { const k = Number(v()); if (k & 7) { const n = Number(v()); o[k >> 3] = b.subarray(i, i += n) } else o[k >> 3] = Number(BigInt.asIntN(64, v())) } return o }
const sha = (a, b) => crypto.createHash(a).update(b).digest(), kdf = (k, s, i) => Buffer.from(crypto.hkdfSync('sha256', k, s, i, 32))
const signed = b => b[0] & 128 ? Buffer.concat([Buffer.from([0]), b]) : b

class Phone {
  constructor(port, name) { this.name = name; this.q = []; this.w = []; this.buf = Buffer.alloc(0); this.sq = 0; this.rq = 0; this.closed = false
    this.s = net.connect(port, '127.0.0.1'); this.s.on('error', () => {}); this.s.on('close', () => { this.closed = true; this.w.splice(0).forEach(f => f(null)) })
    this.s.on('data', d => { this.buf = Buffer.concat([this.buf, d]); while (this.buf.length >= 4 && this.buf.length >= 4 + this.buf.readUInt32BE()) { const n = this.buf.readUInt32BE(); const m = this.buf.subarray(4, 4 + n); this.buf = this.buf.subarray(4 + n); this.w.length ? this.w.shift()(m) : this.q.push(m) } }) }
  raw(b) { const n = Buffer.alloc(4); n.writeUInt32BE(b.length); return new Promise(r => this.s.write(Buffer.concat([n, b]), r)) }
  next() { return this.q.length ? Promise.resolve(this.q.shift()) : this.closed ? Promise.resolve(null) : new Promise(r => this.w.push(r)) }
  async hello(badCommit) {
    const n = Buffer.from(this.name), info = Buffer.concat([Buffer.from([2]), crypto.randomBytes(16), Buffer.from([n.length]), n])
    await this.raw(P({ 1: 1, 2: P({ 1: 1, 2: P({ 1: 'ABCD', 2: this.name, 5: [5], 6: info }) }) }))
    const e = crypto.createECDH('prime256v1'); e.generateKeys(); const pub = e.getPublicKey()
    const fin = P({ 1: 4, 2: P({ 1: P({ 1: 1, 2: P({ 1: signed(pub.subarray(1, 33)), 2: signed(pub.subarray(33)) }) }) }) })
    const init = P({ 1: 2, 2: P({ 1: 1, 2: crypto.randomBytes(32), 3: P({ 1: 100, 2: badCommit ? crypto.randomBytes(64) : sha('sha512', fin) }), 4: 'AES_256_CBC-HMAC_SHA256' }) })
    await this.raw(init); const server = await this.next(); if (!server) return false
    const k = D(D(D(D(server)[2])[4])[2]), pad = b => Buffer.concat([Buffer.alloc(32), b]).subarray(-32)
    await this.raw(fin); await this.raw(P({ 1: 1, 2: P({ 1: 2, 3: P({ 1: 0, 3: 1, 4: P({ 1: 1 }) }) }) }))
    const z = sha('sha256', e.computeSecret(Buffer.concat([Buffer.from([4]), pad(k[1]), pad(k[2])]))), m = Buffer.concat([init, server])
    const auth = kdf(z, 'UKEY2 v1 auth', m), next = kdf(z, 'UKEY2 v1 next', m), d2d = sha('sha256', 'D2D'), sm = sha('sha256', 'SecureMessage')
    const c = kdf(next, d2d, 'client'), s = kdf(next, d2d, 'server')
    this.k = { se: kdf(c, sm, 'ENC:2'), sm: kdf(c, sm, 'SIG:1'), re: kdf(s, sm, 'ENC:2'), rm: kdf(s, sm, 'SIG:1') }
    let h = 0, x = 1; for (const b of auth) { h = (h + (b << 24 >> 24) * x) % 9973; x = x * 31 % 9973 } this.pin = String(Math.abs(h)).padStart(4, '0')
    const r = await this.next(); if (!r) return false
    return D(D(D(r)[2])[3])[3] === 1 }
  send(frame, o = {}) { const iv = crypto.randomBytes(16), c = crypto.createCipheriv('aes-256-cbc', this.k.se, iv); this.sq += o.skip ? 2 : 1
    const body = Buffer.concat([c.update(P({ 1: frame, 2: this.sq })), c.final()]), hb = P({ 1: P({ 1: 1, 2: 2, 5: iv, 6: P({ 1: 13, 2: 1 }) }), 2: body })
    const mac = crypto.createHmac('sha256', this.k.sm).update(hb).digest(); if (o.tamper) mac[0] ^= 1
    return this.raw(P({ 1: hb, 2: mac })) }
  async recv() { const b = await this.next(); if (!b) return null; const m = D(b), hb = D(m[1])
    if (!crypto.createHmac('sha256', this.k.rm).update(m[1]).digest().equals(m[2])) throw Error('bad mac from Mac')
    const c = crypto.createDecipheriv('aes-256-cbc', this.k.re, D(hb[1])[5]), d = D(Buffer.concat([c.update(hb[2]), c.final()])); if (d[2] !== ++this.rq) throw Error('bad sequence from Mac'); return D(D(d[1])[2]) }
  chunk(id, type, total, off, body, last, o) { return this.send(P({ 1: 1, 2: P({ 1: 3, 4: P({ 1: 1, 2: P({ 1: id, 2: type, 3: total }), 3: P({ 1: last ? 1 : 0, 2: off, ...(body ? { 3: body } : {}) }) }) }) }), o) }
  async bytes(id, b) { await this.chunk(id, 1, b.length, 0, b, false); await this.chunk(id, 1, b.length, b.length, null, true) }
  share(v) { return this.bytes(BigInt.asIntN(64, crypto.randomBytes(8).readBigUInt64BE()), P({ 1: 1, 2: P(v) })) }
  async frame(type) { for (;;) { const f = await this.recv(); if (!f || f[1] === 6) return null; if (f[1] === 5) { this.pings = (this.pings || 0) + 1; continue }
    const p = D(f[4]), c = D(p[3]); if (!c[3]) continue; const v = D(D(c[3])[2]); if (v[1] === type) return v; if (v[1] === 6) return null } }
  async offer(files, texts = []) { if (!await this.hello()) return 'refused'
    await this.frame(3); await this.share({ 1: 3, 4: P({ 1: crypto.randomBytes(72), 2: crypto.randomBytes(6) }) })
    const r = await this.frame(4); if (D(r[5])[1] !== 3) return 'bad result'; await this.share({ 1: 4, 5: P({ 1: 3 }) })
    await this.send(P({ 1: 1, 2: P({ 1: 5, 6: P({ 1: 0 }) }) }))
    await this.share({ 1: 1, 2: P({ 1: files.map(f => P({ 1: f.name, 2: 5, 3: f.id, 4: f.size ?? f.data.length, 5: 'application/octet-stream' })), 2: texts.map(t => P({ 2: t.body.slice(0, 10), 3: t.type, 4: t.id, 5: Buffer.byteLength(t.body) })) }) })
    const a = await this.frame(2); return a ? D(a[3])[1] : null }
  async file(f, upto = f.data.length) { let o = 0; while (o < upto) { const n = Math.min(512 << 10, upto - o); await this.chunk(f.id, 2, f.size ?? f.data.length, o, f.data.subarray(o, o + n), false); o += n } if (upto === f.data.length) await this.chunk(f.id, 2, f.data.length, o, null, true) }
  async end() { while (await this.recv().catch(() => null)); }
}

const mac = spawn(bin, ['quickshare', dir]); let log = ''; mac.stdout.on('data', d => log += d)
const until = async (re, ms = 6000) => { for (let t = 0; t < ms; t += 20) { if (re.test(log)) return true; await sleep(20) } return false }
await until(/PORT \d+/); const port = +/PORT (\d+)/.exec(log)[1], leftovers = tmpBefore(); let id = -5000000000n
const F = (name, data) => ({ name, data, id: id-- }), begin = n => { log = ''; return new Phone(port, n) }, saved = n => fs.readFileSync(path.join(dir, n))

const ad = spawn('dns-sd', ['-Z', '_FC9F5ED42C8A._tcp', 'local']); let adv = ''; ad.stdout.on('data', d => adv += d); await sleep(1500); ad.kill()
const txts = [...adv.matchAll(/n=([\w-]+)/g)].map(m => Buffer.from(m[1], 'base64url')), mine = txts.find(b => b.subarray(18).toString() === 'Test Mac é')
check('advertised for Quick Share as a visible laptop', !!mine && mine[0] === 6 && mine[17] === Buffer.byteLength('Test Mac é'), adv)

{ const big = F('photo ü.jpg', crypto.randomBytes(40e6 | 0)), empty = F('empty.txt', Buffer.alloc(0)), evil = F('../../.evil.sh', Buffer.from('x')), dup = F('photo ü.jpg', Buffer.from('second'))
  const p = begin('Pixel'), t = Date.now(); check('accepted', await p.offer([big, empty, evil, dup]) === 1); for (const f of [big, empty, evil, dup]) await p.file(f); await p.end()
  check('all files done', await until(/DONE/), log); check(`same code on both sides (${p.pin})`, log.includes(`ASK ${p.pin} `), log); check('keep-alive answered', p.pings > 0)
  check(`40 MB intact, ${(40 / ((Date.now() - t) / 1000)).toFixed(0)} MB/s`, saved('photo ü.jpg').equals(big.data)); check('empty file', saved('empty.txt').length === 0)
  check('same name kept both', saved('photo ü (1).jpg').toString() === 'second'); const names = fs.readdirSync(dir); check('path in a name cannot escape the folder', names.length === 4 && names.every(n => !n.startsWith('.')), names.join()) }
{ const p = begin('Pixel text'); await p.offer([], [{ id: 7, type: 1, body: 'héllo' }, { id: 8, type: 2, body: 'https://example.com/a' }]); await p.bytes(7, Buffer.from('héllo')); await p.bytes(8, Buffer.from('https://example.com/a')); await p.end(); await until(/DONE/)
  check('text and link', log.includes('TEXT text héllo') && log.includes('TEXT link https://example.com/a') && log.includes('DONE'), log) }
const n0 = fs.readdirSync(dir).length
{ const p = begin('decline'); check('declined reaches the phone', await p.offer([F('no.bin', Buffer.from('no'))]) === 2); await p.end(); check('decline ends the request', await until(/WITHDRAWN/), log) }
{ const f = F('early.bin', Buffer.from('early')), p = begin('ignore'); p.offer([f]).catch(() => {}); await until(/ASK/); await p.file(f); check('data before accepting is refused', await until(/FAILED/), log); p.s.destroy() }
{ const f = F('cut.bin', crypto.randomBytes(3e6)), p = begin('cut'); await p.offer([f]); await p.file(f, 1e6); await sleep(200); p.s.destroy(); check('lost connection reported', await until(/FAILED The connection/), log) }
{ const f = F('more.bin', crypto.randomBytes(3e6)); f.size = 10; const p = begin('more'); await p.offer([f]); await p.file(f); check('more data than announced is refused', await until(/FAILED/), log) }
{ const f = F('less.bin', crypto.randomBytes(3e6)); f.size = 4e6; const p = begin('less'); await p.offer([f]); await p.file(f); check('incomplete file is refused', await until(/FAILED .*incomplete/), log) }
{ const f = F('t.bin', Buffer.from('abc')), p = begin('tamper'); await p.offer([f]); await p.chunk(f.id, 2, 3, 0, f.data, false, { tamper: true }); check('altered data is refused', await until(/FAILED Could not verify/), log) }
{ const f = F('s.bin', Buffer.from('abc')), p = begin('skip'); await p.offer([f]); await p.chunk(f.id, 2, 3, 0, f.data, false, { skip: true }); check('missing message is noticed', await until(/FAILED Data arrived out/), log) }
{ const f = F('stop.bin', crypto.randomBytes(120e6)), p = begin("stop"); await p.offer([f]); p.file(f).catch(() => {}); check('cancel on the Mac reaches the phone', await p.frame(99).catch(() => 'x') === null && await until(/FAILED Cancelled/), log); p.s.destroy() }
{ const p = begin('commit'); check('swapped key is refused', await p.hello(true) === false && !log.includes('ASK')) }
{ log = ''; for (let i = 0; i < 300; i++) { const s = net.connect(port, '127.0.0.1'); s.on('error', () => {}); const b = crypto.randomBytes(1 + i % 90), h = Buffer.alloc(4); h.writeUInt32BE(b.length); s.write(i % 3 ? Buffer.concat([h, b]) : crypto.randomBytes(40)); await new Promise(r => s.once('close', r)) .catch(() => {}) }
  const p = begin('after'), f = F('after.txt', Buffer.from('fine')); await p.offer([f]); await p.file(f); await p.end(); check('still works after 300 garbage connections', await until(/DONE after.txt/) && mac.exitCode === null, log) }
check('nothing left behind', fs.readdirSync(dir).length === n0 + 1 && tmpBefore() === leftovers, fs.readdirSync(dir).join())
mac.kill(); fs.rmSync(dir, { recursive: true }); console.log(fails ? `${fails} failed` : 'All checks passed'); process.exit(fails ? 1 : 0)
