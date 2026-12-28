import { randomBytes, createHmac } from 'node:crypto'
import { createServer } from 'node:http'
import { WebSocketServer } from 'ws'
import { verifyEvent } from 'nostr-tools'

const hex = /^[a-f0-9]{64}$/
const token = () => randomBytes(32).toString('hex')
const seconds = () => Math.floor(Date.now() / 1000)
const callSeconds = 3600

export function validateVoiceConfig({ mode = 'allowlist', bots = [], urls = [], secret, endpoint }) {
  const uri = new URL(endpoint)
  if (uri.protocol !== 'wss:' || uri.origin + '/v1' !== endpoint ||
      !['open', 'allowlist'].includes(mode) ||
      !Array.isArray(bots) || (mode === 'allowlist' && !bots.length) || !bots.every(key => typeof key === 'string' && hex.test(key))) {
    throw Error('Expected a wss://host/v1 endpoint and bot public keys in hex')
  }
  if (!Array.isArray(urls) || urls.length > 8 || urls.some(url =>
    typeof url !== 'string' || !/^(?:stun|turns?):[a-z0-9.-]+(?::\d{1,5})?(?:\?transport=(?:udp|tcp))?$/i.test(url)) ||
    (urls.some(url => /^turn/i.test(url)) && (typeof secret !== 'string' || secret.length < 16))) {
    throw Error('Invalid ICE URLs or missing TURN REST secret')
  }
}

// coturn REST credentials expire after the maximum call length plus setup margin.
function ice({ urls = [], secret }) {
  const username = (seconds() + callSeconds + 300) + ':' + token().slice(0, 16)
  return urls.map(url => /^turn/i.test(url) ? {
    urls: url, username, credential: createHmac('sha1', secret).update(username).digest('base64'),
  } : { urls: url })
}

export function createVoiceServer(config, { wake = null } = {}) {
  validateVoiceConfig(config)
  const bots = new Map()
  const limits = new Map()
  // A call can outlive an absent listener only while its signed caller stays
  // on this socket. The push daemon redeems a one-use random ticket over TLS.
  const waiting = new Map()
  const tickets = new Map()
  const server = createServer((req, res) => {
    if (req.method === 'POST' && req.url === '/v1/redeem') {
      const ticket = /^Bearer ([0-9a-f]{64})$/.exec(req.headers.authorization ?? '')?.[1]
      const call = tickets.get(ticket)
      if (!call || call.deadline <= seconds() || call.caller.readyState !== 1) return res.writeHead(404).end()
      tickets.delete(ticket)
      return res.writeHead(200, { 'content-type': 'application/json', 'cache-control': 'no-store' })
        .end(JSON.stringify({ recipient: call.to, wake: call.wake }))
    }
    res.writeHead(req.url === '/healthz' ? 200 : 404).end()
  })
  const ws = new WebSocketServer({ noServer: true, maxPayload: 65536, perMessageDeflate: false })
  server.on('upgrade', (req, socket, head) => {
    if (req.url !== '/v1' || ws.clients.size >= 128) return socket.destroy()
    ws.handleUpgrade(req, socket, head, client => ws.emit('connection', client))
  })
  const send = (client, frame) => {
    if (client.bufferedAmount > 131072) return client.terminate()
    client.send(JSON.stringify(frame))
  }
  function finish(call) {
    if (!call || call.caller.call !== call) return
    if (!call.bot) {
      waiting.delete(call.to)
      tickets.delete(call.ticket)
      call.caller.call = null
      call.caller.close(1008, 'Unavailable')
      return
    }
    call.bot.call = call.caller.call = null
    send(call.bot, { type: 'ended', id: call.id })
    send(call.caller, { type: 'ended', id: call.id })
    call.caller.close()
  }
  const timer = setInterval(() => {
    for (const [key, until] of limits) if (until <= seconds()) limits.delete(key)
    for (const client of ws.clients) {
      if (!client.alive || (!client.key && client.deadline < seconds())) {
        client.terminate()
        continue
      }
      if (client.call?.deadline <= seconds()) finish(client.call)
      client.alive = false
      client.ping()
    }
  }, 10000)
  server.on('close', () => clearInterval(timer))
  ws.on('connection', client => {
    client.alive = true
    client.deadline = seconds() + 10
    client.on('pong', () => { client.alive = true })
    client.on('error', () => client.terminate())
    client.on('close', () => {
      if (bots.get(client.key) === client) bots.delete(client.key)
      finish(client.call)
    })
    const challenge = token()
    let pending
    send(client, { type: 'challenge', challenge })
    client.on('message', (data, binary) => {
      try {
        if (binary || client.readyState !== 1) throw Error()
        const event = JSON.parse(data.toString())
        if (!client.key && seconds() > client.deadline) throw Error()
        if (Array.isArray(event) && event[0] === 'AUTH') {
          const auth = event[1]
          const matches = (name, value) => {
            const tags = auth.tags.filter(tag => tag[0] === name)
            return tags.length === 1 && tags[0][1] === value
          }
          let valid = false
          try {
            valid = pending && event.length === 2 && auth.kind === 22242 &&
              auth.pubkey === pending.key && auth.content === '' &&
              Number.isSafeInteger(auth.created_at) && Math.abs(seconds() - auth.created_at) <= 60 &&
              verifyEvent(auth) && matches('relay', config.endpoint) &&
              matches('challenge', pending.nonce) && !bots.has(pending.key) &&
              (config.mode === 'open' || config.bots.includes(pending.key))
          } catch { valid = false }
          if (!valid) {
            send(client, ['OK', typeof auth?.id === 'string' ? auth.id : '', false, 'restricted: registration denied'])
            throw Error()
          }
          const held = waiting.get(pending.key)
          if (pending.wake && (!held || held.wake !== pending.wake)) throw Error()
          client.key = pending.key
          pending = null
          bots.set(client.key, client)
          send(client, ['OK', auth.id, true, ''])
          send(client, { type: 'registered' })
          if (held) {
            if (held.deadline <= seconds() || held.caller.readyState !== 1) return finish(held)
            waiting.delete(client.key)
            tickets.delete(held.ticket)
            held.bot = client
            client.call = held
            send(client, { type: 'call', event: held.event, wake: held.wake })
          }
          return
        }
        if (pending || event.kind !== 20078 || !Number.isSafeInteger(event.created_at) ||
            Math.abs(seconds() - event.created_at) > 60 || !verifyEvent(event)) throw Error()
        const msg = JSON.parse(event.content)
        const key = event.pubkey
        if (msg.endpoint !== config.endpoint || msg.challenge !== challenge) throw Error()
        if (!client.key) {
          if (msg.op === 'register') {
            pending = { key, nonce: token(), wake: msg.wake }
            return send(client, ['AUTH', pending.nonce])
          }
          client.key = key
          const bot = bots.get(msg.to)
          if (msg.op !== 'call' || typeof msg.id !== 'string' || !hex.test(msg.id) ||
              typeof msg.to !== 'string' || !hex.test(msg.to) || bot?.call || waiting.has(msg.to) ||
              key === msg.to || limits.has(key) || limits.size >= 4096) throw Error()
          if (!bot) {
            if (!wake || config.mode !== 'open' || msg.peer !== 'v1' || waiting.size >= 32) throw Error()
            limits.set(key, seconds() + 5)
            const held = { id: msg.id, event, to: msg.to, wake: token(), ticket: token(),
              caller: client, stage: 'accept', deadline: seconds() + 35 }
            client.call = held
            waiting.set(msg.to, held)
            tickets.set(held.ticket, held)
            void wake(held.ticket).catch(() => {
              if (waiting.get(msg.to) === held) finish(held)
            })
            return
          }
          limits.set(key, seconds() + 5)
          client.call = bot.call = { id: msg.id, bot, caller: client, stage: 'accept', deadline: seconds() + 40 }
          return send(bot, { type: 'call', event })
        }
        const call = client.call
        if (client.key !== key) throw Error()
        // Media teardown and signaling close race. A late bot reply to a
        // departed peer must never tear down its next call or registration.
        if (bots.get(key) === client && ['end', 'answer', 'accept'].includes(msg.op) &&
            (!call || call.id !== msg.id || msg.to !== call.caller.key)) return
        if (!call?.bot || call.id !== msg.id) throw Error()
        const isBot = call.bot === client
        const peer = isBot ? call.caller : call.bot
        if (msg.to !== peer.key) throw Error()
        if (msg.op === 'end') return finish(call)
        if (msg.op !== call.stage || isBot !== (msg.op !== 'offer')) throw Error()
        if (msg.op === 'accept') {
          call.deadline = seconds() + 40
          call.stage = 'offer'
          call.accept = event.id
          send(client, { type: 'ice', id: call.id, ice: ice(config) })
          return send(peer, { type: 'accept', event, ice: ice(config) })
        }
        if (!['offer', 'answer'].includes(msg.op) || msg.accept !== call.accept ||
            typeof msg.sdp !== 'string' || !msg.sdp.includes('a=fingerprint:')) throw Error()
        if (isBot) call.deadline = seconds() + callSeconds
        call.stage = isBot ? 'live' : 'answer'
        send(peer, { type: msg.op, event })
      } catch {
        client.close(1008, 'Unavailable')
      }
    })
  })
  return server
}
