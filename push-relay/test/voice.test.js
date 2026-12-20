import test from 'node:test'
import assert from 'node:assert/strict'
import { once, on } from 'node:events'
import { createHmac } from 'node:crypto'
import { finalizeEvent, generateSecretKey, getPublicKey } from 'nostr-tools'
import WebSocket from 'ws'
import { createVoiceServer } from '../src/voice.js'

const endpoint = 'wss://voice.solife.me/v1'
const secret = 'test-only-test-only'
const id = 'a'.repeat(64)
async function setup(t, config = {}) {
  const botKey = generateSecretKey()
  const server = createVoiceServer({ endpoint, bots: [getPublicKey(botKey)], urls: ['turn:example.org:3478'], secret, ...config })
  server.listen(0, '127.0.0.1')
  t.after(() => server.close())
  await once(server, 'listening')
  async function connect(key = generateSecretKey()) {
    const ws = new WebSocket('ws://127.0.0.1:' + server.address().port + '/v1')
    t.after(() => ws.terminate())
    const messages = on(ws, 'message')
    const receive = async () => JSON.parse((await messages.next()).value[0])
    const { challenge } = await receive()
    const sign = (op, to, extra) => finalizeEvent({ kind: 20078, created_at: Math.floor(Date.now()/1000),
      tags: [], content: JSON.stringify({ endpoint, challenge, op, to, id, ...extra }) }, key)
    const auth = (nonce, overrides = {}, signer = key) => finalizeEvent({
      kind: 22242, created_at: Math.floor(Date.now()/1000), content: '',
      tags: [['relay', endpoint], ['challenge', nonce]], ...overrides
    }, signer)
    async function register() {
      ws.send(JSON.stringify(sign('register')))
      const [type, nonce] = await receive()
      assert.equal(type, 'AUTH')
      return auth(nonce)
    }
    return { ws, receive, sign, register, auth, send: (...args) => ws.send(JSON.stringify(sign(...args))), key: getPublicKey(key) }
  }
  const bot = await connect(botKey)
  const event = await bot.register()
  const ok = bot.receive()
  const registered = bot.receive()
  bot.ws.send(JSON.stringify(['AUTH', event]))
  assert.deepEqual(await ok, ['OK', event.id, true, ''])
  assert.equal((await registered).type, 'registered')
  return { bot, connect }
}

test('authenticated bot admits a caller before either receives ephemeral credentials', async t => {
  const { bot, connect } = await setup(t)
  const caller = await connect()
  caller.send('call', bot.key)
  const incoming = await bot.receive()
  assert.equal(incoming.event.pubkey, caller.key)
  assert.equal(incoming.ice, undefined)
  const accepted = bot.receive()
  bot.send('accept', caller.key)
  const { event, ice } = await caller.receive()
  assert.notEqual((await accepted).ice[0].username, ice[0].username)
  assert.equal(ice[0].credential, createHmac('sha1', secret).update(ice[0].username).digest('base64'))
  const offer = { accept: event.id, sdp: 'a=fingerprint:abc' }
  caller.send('offer', bot.key, offer)
  assert.equal((await bot.receive()).type, 'offer')
  bot.send('answer', caller.key, offer)
  assert.equal((await caller.receive()).type, 'answer')
  caller.ws.terminate()
  assert.equal((await bot.receive()).type, 'ended')
})

test('rejects replay on a new socket and modified signatures', async t => {
  const { bot, connect } = await setup(t)
  const old = (await connect()).sign('call', bot.key)
  for (const change of [() => old, c => ({ ...c.sign('call', bot.key), content: '{}' })]) {
    const client = await connect()
    client.ws.send(JSON.stringify(change(client)))
    assert.equal((await once(client.ws, 'close'))[0], 1008)
  }
})

test('decline never discloses ICE credentials, and frees the bot for the next caller', async t => {
  const { bot, connect } = await setup(t)
  const caller = await connect()
  caller.send('call', bot.key)
  await bot.receive()
  const busy = await connect()
  busy.send('call', bot.key)
  assert.equal((await once(busy.ws, 'close'))[0], 1008)
  const ended = bot.receive()
  bot.send('end', caller.key)
  assert.deepEqual(await caller.receive(), { type: 'ended', id })
  assert.deepEqual(await ended, { type: 'ended', id })
  const next = await connect()
  next.send('call', bot.key)
  assert.equal((await bot.receive()).event.pubkey, next.key)
})

test('wrong acceptance cannot authorize a signed offer from another call', async t => {
  const { bot, connect } = await setup(t)
  const caller = await connect()
  caller.send('call', bot.key)
  await bot.receive()
  const granted = bot.receive()
  bot.send('accept', caller.key)
  await granted
  await caller.receive()
  const ended = bot.receive()
  caller.send('offer', bot.key, { accept: 'b'.repeat(64), sdp: 'a=fingerprint:abc' })
  assert.equal((await once(caller.ws, 'close'))[0], 1008)
  assert.deepEqual(await ended, { type: 'ended', id })
})

test('TURN without a shared secret and plaintext endpoints are rejected at startup', () => {
  const bots = ['a'.repeat(64)]
  assert.throws(() => createVoiceServer({ bots, endpoint, urls: ['turn:turn.example'] }))
  assert.throws(() => createVoiceServer({ bots, endpoint: 'ws://host/v1' }))
})

test('a late bot hangup after WebRTC disconnect leaves the registration usable', async t => {
  const { bot, connect } = await setup(t)
  const first = await connect()
  first.send('call', bot.key)
  await bot.receive()
  first.ws.terminate()
  assert.equal((await bot.receive()).type, 'ended')
  const next = await connect()
  next.send('call', bot.key, { id: 'e'.repeat(64) })
  assert.equal((await bot.receive()).event.pubkey, next.key)
  bot.send('end', first.key)
  bot.send('accept', next.key, { id: 'e'.repeat(64) })
  assert.equal((await next.receive()).type, 'accept')
})

test('allowlist denies a valid NIP-42 signature by an unlisted bot', async t => {
  const { connect } = await setup(t)
  const other = await connect()
  const event = await other.register()
  other.ws.send(JSON.stringify(['AUTH', event]))
  assert.deepEqual((await other.receive()).slice(0, 3), ['OK', event.id, false])
})

test('open requires fresh, socket-bound NIP-42 from the registering key', async t => {
  const { connect } = await setup(t, { mode: 'open', bots: [] })
  const key = generateSecretKey()
  const replay = await (await connect(key)).register()
  for (const alter of [
    () => replay,
    (c, e) => c.auth(e.tags[1][1], {}, generateSecretKey()),
    (c, e) => c.auth(e.tags[1][1], { created_at: e.created_at - 180 }),
    (c, e) => c.auth('', { tags: [['relay', 'wss://other/v1'], e.tags[1]] }),
    (c, e) => ({ ...e, sig: '0'.repeat(128) }),
  ]) {
    const c = await connect(key)
    const event = alter(c, await c.register())
    c.ws.send(JSON.stringify(['AUTH', event]))
    assert.deepEqual((await c.receive()).slice(0, 3), ['OK', event.id, false])
  }
  const pending = await connect()
  await pending.register()
  pending.send('register')
  assert.equal((await once(pending.ws, 'close'))[0], 1008)
  assert.throws(() => createVoiceServer({ endpoint, mode: 'unknown', bots: [pending.key] }))
  assert.throws(() => createVoiceServer({ endpoint, bots: [] }))
})
