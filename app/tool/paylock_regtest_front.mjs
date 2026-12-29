// A node's address as the app knows it, for tool/paylock_ambra.py: an Esplora server for each chain
// (/api, /testnet4/api, the web wallet's shim over the nodes' RPC) and the order-book relay (/seqob).
// Prints its address. The test chain writes addresses its own way and the app as the testnet does, so
// an address is asked for by its script.
import http from 'node:http'
import net from 'node:net'
import { createHash } from 'node:crypto'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const P = JSON.parse(process.env.PLT)
const web = (f) => import(pathToFileURL(join(process.env.WEBWALLET, f)).href)
const { startEsploraShim } = await web('tooling/esplora-shim.mjs')
const { btc } = await web('btc.js')
const seq = await startEsploraShim({ rpc: P.seq, port: 0 }), bitcoin = await startEsploraShim({ rpc: P.btc, port: 0 })
const scriptHash = (a) => createHash('sha256').update(btc.OutScript.encode(btc.Address(btc.TEST_NETWORK).decode(a))).digest('hex')
const target = (url) => {
  for (const [prefix, to] of [['/testnet4/api', bitcoin.url], ['/api', seq.url], ['/seqob', P.relay]])
    if (url.startsWith(prefix + '/') && to)
      return { at: new URL(to), path: url.slice(prefix.length).replace(/^\/address\/([^/]+)\//, (_, a) => `/scripthash/${scriptHash(a)}/`) }
  return null
}
const server = http.createServer((req, res) => {
  const t = target(req.url)
  if (!t) { res.writeHead(404); return res.end('not served here') }
  const up = http.request({ host: t.at.hostname, port: t.at.port, method: req.method, path: t.path, headers: req.headers }, (r) => { res.writeHead(r.statusCode, r.headers); r.pipe(res) })
  up.on('error', () => { res.writeHead(502); res.end() })
  req.pipe(up)
})
server.on('upgrade', (req, socket, head) => {
  const t = target(req.url)
  if (!t) return socket.destroy()
  const up = net.connect(Number(t.at.port), t.at.hostname, () => {
    up.write(`${req.method} ${t.path} HTTP/1.1\r\n` + req.rawHeaders.reduce((s, h, i) => s + (i % 2 ? h + '\r\n' : h + ': '), '') + '\r\n')
    up.write(head); up.pipe(socket); socket.pipe(up)
  })
  for (const s of [up, socket]) s.on('error', () => { up.destroy(); socket.destroy() })
})
server.listen(0, '127.0.0.1', () => console.log(JSON.stringify({ origin: `http://127.0.0.1:${server.address().port}` })))
