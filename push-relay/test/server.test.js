import assert from 'node:assert/strict'
import { mkdtemp, readFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'
import test from 'node:test'
import { finalizeEvent, generateSecretKey, getPublicKey } from 'nostr-tools'
import WebSocket from 'ws'

import { createHash } from 'node:crypto'
import { clientAddressKey, createTaskifyPushServer, sendRelayFrame } from '../src/server.js'
import { RelayStore } from '../src/store.js'

const registrationVectors = JSON.parse(await readFile(
  new URL('../../taskify-core/fixtures/dm-push-registration-vectors.json', import.meta.url),
  'utf8',
)).vectors
const relayPackageVersion = JSON.parse(await readFile(
  new URL('../package.json', import.meta.url),
  'utf8',
)).version

function nextFrame(socket, predicate = () => true) {
  return new Promise((resolve, reject) => {
    const onMessage = (data) => {
      const frame = JSON.parse(data.toString())
      if (!predicate(frame)) return
      cleanup()
      resolve(frame)
    }
    const onError = (error) => {
      cleanup()
      reject(error)
    }
    const cleanup = () => {
      socket.off('message', onMessage)
      socket.off('error', onError)
    }
    socket.on('message', onMessage)
    socket.on('error', onError)
  })
}

async function connectAndAuthenticate(port, secretKey, extraTags = []) {
  const socket = new WebSocket(`ws://127.0.0.1:${port}`)
  const challengeFrame = await nextFrame(socket, (frame) => frame[0] === 'AUTH')
  const authEvent = finalizeEvent(
    {
      kind: 22_242,
      created_at: Math.floor(Date.now() / 1000),
      tags: [
        ['relay', 'wss://push.solife.me'],
        ['challenge', challengeFrame[1]],
        ...extraTags,
      ],
      content: '',
    },
    secretKey,
  )
  socket.send(JSON.stringify(['AUTH', authEvent]))
  const acknowledgement = await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === authEvent.id)
  assert.equal(acknowledgement[2], true)
  return socket
}

test('authenticated NIP-17 delivery stores, wakes APNs, and is readable only by the recipient', async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory })
  await store.load()
  const sentRegistrations = []
  const sentPreviews = []
  const server = createTaskifyPushServer({
    config: {
      port: 0,
      publicBaseURL: 'https://push.solife.me',
      publicRelayURL: 'wss://push.solife.me',
    },
    store,
    apnsClient: {
      async send(registration, previewURL) {
        sentRegistrations.push(registration)
        sentPreviews.push(previewURL)
        return { status: 200, reason: null }
      },
    },
    logger: { info() {} },
  })
  const address = await server.start(0)
  t.after(() => server.stop())

  const relayInfoResponse = await fetch(`http://127.0.0.1:${address.port}/`, {
    headers: { accept: 'application/nostr+json' },
  })
  assert.equal(relayInfoResponse.status, 200)
  assert.match(relayInfoResponse.headers.get('content-type'), /^application\/nostr\+json/)
  const relayInfo = await relayInfoResponse.json()
  assert.deepEqual(relayInfo.supported_nips, [1, 9, 11, 17, 42, 56, 59, 98])
  assert.equal(relayInfo.version, relayPackageVersion)

  const senderKey = generateSecretKey()
  const recipientKey = generateSecretKey()
  const senderPubkey = getPublicKey(senderKey)
  const recipientPubkey = getPublicKey(recipientKey)
  await store.putRegistration(recipientPubkey, 'phone-1', {
    deviceToken: '12'.repeat(32),
    environment: 'production',
  })

  const senderSocket = await connectAndAuthenticate(address.port, senderKey)
  t.after(() => senderSocket.close())
  const giftWrap = finalizeEvent(
    {
      kind: 1059,
      created_at: Math.floor(Date.now() / 1000),
      tags: [['p', recipientPubkey]],
      content: 'opaque-encrypted-gift-wrap',
    },
    generateSecretKey(),
  )
  senderSocket.send(JSON.stringify(['EVENT', giftWrap]))
  const saved = await nextFrame(senderSocket, (frame) => frame[0] === 'OK' && frame[1] === giftWrap.id)
  assert.deepEqual(saved.slice(2), [true, 'saved'])

  await server.processPushJobs()
  assert.equal(sentRegistrations.length, 1)
  assert.match(sentPreviews[0], /^https:\/\/push\.solife\.me\/v1\/previews\/[A-Za-z0-9_-]{43}$/)
  assert.equal(store.duePushJobs(Number.MAX_SAFE_INTEGER).length, 0)

  const previewResponse = await fetch(
    sentPreviews[0].replace('https://push.solife.me', `http://127.0.0.1:${address.port}`),
  )
  assert.equal(previewResponse.status, 200)
  assert.equal(previewResponse.headers.get('cache-control'), 'no-store')
  assert.deepEqual(await previewResponse.json(), JSON.parse(JSON.stringify({ event: giftWrap })))
  const secondFetch = await fetch(
    sentPreviews[0].replace('https://push.solife.me', `http://127.0.0.1:${address.port}`),
  )
  assert.equal(secondFetch.status, 404, 'a preview URL works once')

  const missingPreview = await fetch(
    `http://127.0.0.1:${address.port}/v1/previews/${'x'.repeat(43)}`,
  )
  assert.equal(missingPreview.status, 404)

  const recipientSocket = await connectAndAuthenticate(address.port, recipientKey)
  t.after(() => recipientSocket.close())
  recipientSocket.send(JSON.stringify(['REQ', 'recipient-inbox', { kinds: [1059], '#p': [recipientPubkey], limit: 10 }]))
  const delivered = await nextFrame(recipientSocket, (frame) => frame[0] === 'EVENT')
  assert.equal(delivered[1], 'recipient-inbox')
  assert.equal(delivered[2].id, giftWrap.id)

  senderSocket.send(JSON.stringify(['REQ', 'forbidden-inbox', { kinds: [1059], '#p': [recipientPubkey] }]))
  const closed = await nextFrame(senderSocket, (frame) => frame[0] === 'CLOSED' && frame[1] === 'forbidden-inbox')
  assert.match(closed[2], /recipient/i)
  assert.notEqual(senderPubkey, recipientPubkey)
})

test('kind 5 requests delete only events signed by the deletion author', async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory })
  await store.load()
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store,
    apnsClient: { async send() { return { status: 200, reason: null } } },
    logger: { info() {} },
  })
  const address = await server.start(0)
  t.after(() => server.stop())

  const authorKey = generateSecretKey()
  const recipientPubkey = getPublicKey(generateSecretKey())
  await store.putRegistration(recipientPubkey, 'phone-1', {
    deviceToken: '12'.repeat(32), environment: 'production',
  })
  const socket = await connectAndAuthenticate(address.port, generateSecretKey())
  t.after(() => socket.close())
  const giftWrap = finalizeEvent({
    kind: 1059,
    created_at: Math.floor(Date.now() / 1000),
    tags: [['p', recipientPubkey]],
    content: 'opaque',
  }, authorKey)
  socket.send(JSON.stringify(['EVENT', giftWrap]))
  await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === giftWrap.id)
  const [alert] = store.duePushJobs(Number.MAX_SAFE_INTEGER)
  assert.equal(store.previewForToken(alert.previewToken)?.id, giftWrap.id)

  const impostorDeletion = finalizeEvent({
    kind: 5, created_at: giftWrap.created_at + 1, tags: [['e', giftWrap.id]], content: '',
  }, generateSecretKey())
  socket.send(JSON.stringify(['EVENT', impostorDeletion]))
  const ignored = await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === impostorDeletion.id)
  assert.deepEqual(ignored.slice(2), [true, 'deleted: 0 events'])
  assert.equal(store.eventsFor(recipientPubkey).length, 1)

  const deletion = finalizeEvent({
    kind: 5, created_at: giftWrap.created_at + 2, tags: [['e', giftWrap.id], ['k', '1059']], content: '',
  }, authorKey)
  socket.send(JSON.stringify(['EVENT', deletion]))
  const removed = await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === deletion.id)
  assert.deepEqual(removed.slice(2), [true, 'deleted: 1 event'])
  assert.equal(store.eventsFor(recipientPubkey).length, 0)
  assert.equal(store.duePushJobs(Number.MAX_SAFE_INTEGER).length, 0)
  assert.equal(store.previewForToken(alert.previewToken), null)
})

test('a Snapstr sender alerts only Snapstr devices and a Taskify sender only Taskify devices', async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory, minimumPushIntervalSeconds: 0 })
  await store.load()
  const sent = []
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store,
    apnsClient: {
      async send(registration) {
        sent.push(registration.installationID)
        return { status: 200, reason: null }
      },
    },
    logger: { info() {} },
  })
  const address = await server.start(0)
  t.after(() => server.stop())

  const recipientPubkey = getPublicKey(generateSecretKey())
  await store.putRegistration(recipientPubkey, 'taskify-phone', { deviceToken: '11'.repeat(32), environment: 'production' })
  await store.putRegistration(recipientPubkey, 'snapstr-phone', {
    deviceToken: '33'.repeat(32), environment: 'production', application: 'snapstr',
  })
  const publish = async (socket) => {
    const wrap = finalizeEvent(
      { kind: 1059, created_at: Math.floor(Date.now() / 1000), tags: [['p', recipientPubkey]], content: 'opaque' },
      generateSecretKey(),
    )
    socket.send(JSON.stringify(['EVENT', wrap]))
    const saved = await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === wrap.id)
    assert.deepEqual(saved.slice(2), [true, 'saved'])
    await server.processPushJobs()
  }

  const snapstrSender = await connectAndAuthenticate(address.port, generateSecretKey(), [['client', 'snapstr']])
  t.after(() => snapstrSender.close())
  await publish(snapstrSender)
  assert.deepEqual(sent, ['snapstr-phone'])

  const taskifySender = await connectAndAuthenticate(address.port, generateSecretKey())
  t.after(() => taskifySender.close())
  await publish(taskifySender)
  assert.deepEqual(sent, ['snapstr-phone', 'taskify-phone'])
})

test('APNs provider-token rejection invalidates the cache and preserves the job for retry', async () => {
  let now = 1_700_000_000
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory, now: () => now })
  await store.load()
  const recipientKey = generateSecretKey()
  const recipientPubkey = getPublicKey(recipientKey)
  await store.putRegistration(recipientPubkey, 'watch-1', {
    deviceToken: '12'.repeat(32),
    environment: 'production',
    platform: 'watchos',
  })
  const giftWrap = finalizeEvent({
    kind: 1059,
    created_at: now,
    tags: [['p', recipientPubkey]],
    content: 'opaque-encrypted-gift-wrap',
  }, generateSecretKey())
  await store.putGiftWrap(giftWrap, { notify: true })

  let sends = 0
  let invalidations = 0
  const warnings = []
  const server = createTaskifyPushServer({
    config: {
      port: 0,
      publicBaseURL: 'https://push.solife.me',
      publicRelayURL: 'wss://push.solife.me',
    },
    store,
    apnsClient: {
      async send() {
        sends += 1
        return sends === 1
          ? { status: 403, reason: 'ExpiredProviderToken' }
          : { status: 200, reason: null }
      },
      invalidateProviderToken() { invalidations += 1 },
    },
    logger: {
      info() {},
      warn(message, details) { warnings.push({ message, details }) },
    },
  })

  await server.processPushJobs()
  assert.equal(invalidations, 1)
  assert.equal(store.duePushJobs(Number.MAX_SAFE_INTEGER).length, 1)
  assert.equal(warnings[0].details.reason, 'ExpiredProviderToken')
  assert.equal('deviceToken' in warnings[0].details, false)

  now += 5
  await server.processPushJobs()
  assert.equal(sends, 2)
  assert.equal(store.duePushJobs(Number.MAX_SAFE_INTEGER).length, 0)
})

test('history honors per-filter limits, newest-first ordering, and ignores limits for live events', async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-sync-audit-'))
  const store = new RelayStore({ dataDirectory: directory })
  await store.load()
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store, apnsClient: { async send() { return { status: 200 } } }, logger: { info() {} },
  })
  const address = await server.start(0)
  t.after(() => server.stop())
  const key = generateSecretKey()
  const recipient = getPublicKey(key)
  await store.putPreference(finalizeEvent({ kind: 10_050, created_at: 1, tags: [['relay', 'wss://push.solife.me']], content: '' }, key))
  const now = Math.floor(Date.now() / 1000)
  const events = [now - 3, now - 2, now - 1, now - 1].map((created_at, index) => finalizeEvent({
    kind: 1059, created_at, tags: [['p', recipient]], content: `opaque-${index}`,
  }, generateSecretKey()))
  for (const event of events) await store.putGiftWrap(event, { notify: false })
  const socket = await connectAndAuthenticate(address.port, key)
  t.after(() => socket.close())
  const received = []
  socket.on('message', (data) => { const frame = JSON.parse(data); if (frame[0] === 'EVENT' && frame[1] === 'audit') received.push(frame[2]) })
  const eose = nextFrame(socket, (frame) => frame[0] === 'EOSE' && frame[1] === 'audit')
  socket.send(JSON.stringify(['REQ', 'audit',
    { kinds: [1059], '#p': [recipient], limit: 1 },
    { kinds: [1059], '#p': [recipient], until: now - 2, limit: 1 },
  ]))
  await eose
  const winner = events.slice(2).sort((a, b) => a.id.localeCompare(b.id))[0]
  assert.deepEqual(received.map((event) => event.id), [winner.id, events[1].id])
  const live = finalizeEvent({ kind: 1059, created_at: now, tags: [['p', recipient]], content: 'live' }, generateSecretKey())
  const incoming = nextFrame(socket, (frame) => frame[0] === 'EVENT' && frame[2]?.id === live.id)
  socket.send(JSON.stringify(['EVENT', live]))
  assert.equal((await incoming)[2].id, live.id)
})

async function serverForTest(t, options = {}) {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory })
  await store.load()
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store,
    apnsClient: { async send() { return { status: 200, reason: null } } },
    logger: { info() {}, warn() {} },
    ...options,
  })
  const address = await server.start(0)
  t.after(() => server.stop())
  return { store, port: address.port }
}

test('APNs registration accepts legacy, iOS, Watch and Mac platforms', async (t) => {
  const { store, port } = await serverForTest(t)
  const secretKey = generateSecretKey()
  const pubkey = getPublicKey(secretKey)
  for (const [index, vector] of registrationVectors.entries()) {
    const installationID = `apple-${index}`
    const path = `/v1/registrations/${installationID}`
    const payload = { deviceToken: vector.deviceToken, environment: 'sandbox' }
    if (vector.requestPlatform) payload.platform = vector.requestPlatform
    const body = Buffer.from(JSON.stringify(payload))
    const response = await fetch(`http://127.0.0.1:${port}${path}`, {
      method: 'PUT',
      headers: {
        authorization: nip98(secretKey, `https://push.solife.me${path}`, 'PUT', body),
        'content-type': 'application/json',
      },
      body,
    })
    assert.equal(response.status, 200, `${vector.name}: ${await response.text()}`)
  }

  assert.deepEqual(
    store.registrationsFor(pubkey).map(({ installationID, platform, deviceToken }) => ({
      installationID,
      platform,
      deviceToken,
    })),
    registrationVectors.map((vector, index) => ({
      installationID: `apple-${index}`,
      platform: vector.storedPlatform,
      deviceToken: vector.storedDeviceToken,
    })),
  )
})

test('the web app can register from its own origin: the preflight passes and errors are readable', async (t) => {
  // The PWA on taskify.solife.me calls this relay cross-origin with a NIP-98 header, so the
  // browser asks first. Without an answer it never sends the request, and reports only a network
  // failure. Authentication is the signature, never a cookie, so any origin may ask.
  const { port } = await serverForTest(t)
  const path = '/v1/registrations/browser-1'
  const preflight = await fetch(`http://127.0.0.1:${port}${path}`, {
    method: 'OPTIONS',
    headers: {
      origin: 'https://taskify.solife.me',
      'access-control-request-method': 'PUT',
      'access-control-request-headers': 'authorization,content-type',
    },
  })
  assert.equal(preflight.status, 204)
  assert.equal(preflight.headers.get('access-control-allow-origin'), '*')
  assert.match(preflight.headers.get('access-control-allow-methods') ?? '', /\bPUT\b/)
  assert.match(preflight.headers.get('access-control-allow-methods') ?? '', /\bDELETE\b/)
  assert.match(preflight.headers.get('access-control-allow-headers') ?? '', /authorization/i)
  assert.match(preflight.headers.get('access-control-allow-headers') ?? '', /content-type/i)
  assert.equal(preflight.headers.get('access-control-allow-credentials'), null)

  // A relay without web push refuses the registration, and the page can read why.
  const secretKey = generateSecretKey()
  const body = Buffer.from(JSON.stringify({
    platform: 'web',
    application: 'taskify',
    subscription: { endpoint: 'https://web.push.apple.com/x', keys: { p256dh: 'a', auth: 'b' } },
  }))
  const refused = await fetch(`http://127.0.0.1:${port}${path}`, {
    method: 'PUT',
    headers: {
      origin: 'https://taskify.solife.me',
      authorization: nip98(secretKey, `https://push.solife.me${path}`, 'PUT', body),
      'content-type': 'application/json',
    },
    body,
  })
  assert.equal(refused.status, 400)
  assert.equal(refused.headers.get('access-control-allow-origin'), '*')
  assert.deepEqual(await refused.json(), { error: 'Web push is not configured on this relay' })
})

test('the relay information document can be read from a web page, as NIP-11 requires', async (t) => {
  const { port } = await serverForTest(t)
  const preflight = await fetch(`http://127.0.0.1:${port}/`, {
    method: 'OPTIONS',
    headers: { origin: 'https://taskify.solife.me', 'access-control-request-method': 'GET', 'access-control-request-headers': 'accept' },
  })
  assert.equal(preflight.status, 204)
  assert.equal(preflight.headers.get('access-control-allow-origin'), '*')
  assert.match(preflight.headers.get('access-control-allow-headers') ?? '', /accept/i)
  assert.match(preflight.headers.get('access-control-allow-methods') ?? '', /\bGET\b/)

  const info = await fetch(`http://127.0.0.1:${port}/`, {
    headers: { origin: 'https://taskify.solife.me', accept: 'application/nostr+json' },
  })
  assert.equal(info.status, 200)
  assert.equal(info.headers.get('access-control-allow-origin'), '*')
  assert.equal((await info.json()).name, 'Taskify Push Relay')
})

test('a request target that URL parsing rejects gets 400 and the server keeps running', async (t) => {
  const { port } = await serverForTest(t)
  const net = await import('node:net')
  for (const target of ['//', '///', '//:', '//?x']) {
    const reply = await new Promise((resolve, reject) => {
      const socket = net.connect(port, '127.0.0.1', () => {
        socket.write(`GET ${target} HTTP/1.1\r\nHost: push.solife.me\r\nConnection: close\r\n\r\n`)
      })
      let data = ''
      socket.on('data', (chunk) => { data += chunk })
      socket.on('end', () => resolve(data))
      socket.on('error', reject)
    })
    assert.match(reply, /^HTTP\/1\.1 400 /, `target ${target}`)
  }
  const health = await fetch(`http://127.0.0.1:${port}/healthz`)
  assert.equal(health.status, 200)
})

test('an unauthenticated socket is refused before its signature is checked', async (t) => {
  const { port } = await serverForTest(t)
  const socket = new WebSocket(`ws://127.0.0.1:${port}`)
  t.after(() => socket.close())
  await nextFrame(socket, (frame) => frame[0] === 'AUTH')
  const forged = { ...finalizeEvent({ kind: 1059, created_at: 1, tags: [['p', 'a'.repeat(64)]], content: 'x' }, generateSecretKey()), sig: '00'.repeat(64) }
  socket.send(JSON.stringify(['EVENT', forged]))
  const reply = await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === forged.id)
  assert.equal(reply[2], false)
  assert.match(reply[3], /^auth-required:/)
})

test('public inbox-preference queries must name the accounts they want', async (t) => {
  const { store, port } = await serverForTest(t)
  const owner = generateSecretKey()
  const preference = finalizeEvent({ kind: 10_050, created_at: 1_700_000_000, tags: [['relay', 'wss://push.solife.me']], content: '' }, owner)
  await store.putPreference(preference)

  const socket = new WebSocket(`ws://127.0.0.1:${port}`)
  t.after(() => socket.close())
  await nextFrame(socket, (frame) => frame[0] === 'AUTH')
  socket.send(JSON.stringify(['REQ', 'everyone', { kinds: [10_050] }]))
  const refused = await nextFrame(socket, (frame) => frame[1] === 'everyone')
  assert.equal(refused[0], 'CLOSED')

  socket.send(JSON.stringify(['REQ', 'named', { kinds: [10_050], authors: [getPublicKey(owner)] }]))
  const found = await nextFrame(socket, (frame) => frame[1] === 'named')
  assert.equal(found[0], 'EVENT')
  assert.equal(found[2].id, preference.id)
})

test('authenticated kind 30078 command catalogs are replaceable and readable by named author', async (t) => {
  const { store, port } = await serverForTest(t)
  const authorKey = generateSecretKey()
  const author = getPublicKey(authorKey)
  const socket = await connectAndAuthenticate(port, authorKey)
  t.after(() => socket.close())
  const publish = async (event) => {
    socket.send(JSON.stringify(['EVENT', event]))
    return nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === event.id)
  }
  const older = finalizeEvent({
    kind: 30_078, created_at: 1_700_000_000, content: '',
    tags: [['d', 'taskify-bot-commands'], ['command', 'old', 'Old command']],
  }, authorKey)
  assert.deepEqual((await publish(older)).slice(2), [true, 'saved'])
  const newer = finalizeEvent({
    kind: 30_078, created_at: 1_700_000_001, content: '',
    tags: [['d', 'taskify-bot-commands'], ['command', 'new', 'New command', 'role:owner']],
  }, authorKey)
  assert.deepEqual((await publish(newer)).slice(2), [true, 'saved'])
  assert.deepEqual((await publish(older)).slice(2), [true, 'duplicate: older replaceable event'])

  const eose = nextFrame(socket, (frame) => frame[0] === 'EOSE' && frame[1] === 'catalog')
  socket.send(JSON.stringify(['REQ', 'catalog', {
    kinds: [30_078], authors: [author], '#d': ['taskify-bot-commands'], limit: 1,
  }]))
  const event = await nextFrame(socket, (frame) => frame[0] === 'EVENT' && frame[1] === 'catalog')
  assert.equal(event[2].id, newer.id)
  assert.match(event[2].tags[1][2], /New command/)
  await eose

  const otherKey = generateSecretKey()
  const other = await connectAndAuthenticate(port, otherKey)
  t.after(() => other.close())
  const spoofed = finalizeEvent({ kind: 30_078, created_at: 1_700_000_002, content: '',
    tags: [['d', 'taskify-bot-commands']] }, authorKey)
  other.send(JSON.stringify(['EVENT', spoofed]))
  const refused = await nextFrame(other, (frame) => frame[0] === 'OK' && frame[1] === spoofed.id)
  assert.equal(refused[2], false)
  assert.match(refused[3], /author must match authenticated pubkey/)
  assert.equal(store.publicEventsFor([author], ['taskify-bot-commands']).length, 1)

  socket.send(JSON.stringify(['REQ', 'everyone', { kinds: [30_078] }]))
  const closed = await nextFrame(socket, (frame) => frame[1] === 'everyone')
  assert.equal(closed[0], 'CLOSED')
})

test('gift wraps are stored only for accounts that use this relay', async (t) => {
  const { store, port } = await serverForTest(t)
  const sender = await connectAndAuthenticate(port, generateSecretKey())
  t.after(() => sender.close())
  const publish = async (event) => {
    sender.send(JSON.stringify(['EVENT', event]))
    return nextFrame(sender, (frame) => frame[0] === 'OK' && frame[1] === event.id)
  }
  const stranger = getPublicKey(generateSecretKey())
  const refused = await publish(finalizeEvent({ kind: 1059, created_at: 1, tags: [['p', stranger]], content: 'x' }, generateSecretKey()))
  assert.equal(refused[2], false)
  assert.match(refused[3], /^restricted:/)
  assert.equal(store.eventsFor(stranger).length, 0)

  const userKey = generateSecretKey()
  await store.putPreference(finalizeEvent({ kind: 10_050, created_at: 1, tags: [['relay', 'wss://push.solife.me']], content: '' }, userKey))
  const accepted = await publish(finalizeEvent({ kind: 1059, created_at: 1, tags: [['p', getPublicKey(userKey)]], content: 'x' }, generateSecretKey()))
  assert.deepEqual(accepted.slice(2), [true, 'saved'])
})

function closed(socket) {
  return new Promise((resolve) => socket.once('close', (code) => resolve(code)))
}

test('sockets beyond the process cap are closed straight away', async (t) => {
  const { port } = await serverForTest(t, { maxSockets: 2 })
  const open = []
  for (let index = 0; index < 2; index += 1) {
    const socket = new WebSocket(`ws://127.0.0.1:${port}`)
    t.after(() => socket.close())
    await nextFrame(socket, (frame) => frame[0] === 'AUTH')
    open.push(socket)
  }
  const extra = new WebSocket(`ws://127.0.0.1:${port}`)
  assert.equal(await closed(extra), 1013)
})

test('a socket that sends too many messages is closed', async (t) => {
  const { port } = await serverForTest(t, { maxSocketMessagesPerTenSeconds: 5 })
  const socket = new WebSocket(`ws://127.0.0.1:${port}`)
  await nextFrame(socket, (frame) => frame[0] === 'AUTH')
  const done = closed(socket)
  for (let index = 0; index < 10; index += 1) socket.send(JSON.stringify(['CLOSE', `s${index}`]))
  assert.equal(await done, 1008)
})

function nip98(secretKey, url, method = 'GET', body = Buffer.alloc(0)) {
  const event = finalizeEvent({
    kind: 27_235,
    created_at: Math.floor(Date.now() / 1000),
    tags: [['u', url], ['method', method], ['payload', createHash('sha256').update(body).digest('hex')], ['nonce', Math.random().toString(16)]],
    content: '',
  }, secretKey)
  return `Nostr ${Buffer.from(JSON.stringify(event)).toString('base64')}`
}

async function previewFixture(t, config = {}) {
  const sentPreviews = []
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory })
  await store.load()
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me', ...config },
    store,
    apnsClient: { async send(_registration, previewURL) { sentPreviews.push(previewURL); return { status: 200, reason: null } } },
    logger: { info() {}, warn() {} },
  })
  const address = await server.start(0)
  t.after(() => server.stop())
  const recipientKey = generateSecretKey()
  const recipient = getPublicKey(recipientKey)
  await store.putRegistration(recipient, 'phone-1', { deviceToken: '12'.repeat(32), environment: 'production' })
  const wrap = finalizeEvent({ kind: 1059, created_at: Math.floor(Date.now() / 1000), tags: [['p', recipient]], content: 'x' }, generateSecretKey())
  await store.putGiftWrap(wrap, { notify: true })
  await server.processPushJobs()
  const publicURL = sentPreviews[0]
  const localURL = publicURL.replace('https://push.solife.me', `http://127.0.0.1:${address.port}`)
  return { recipientKey, publicURL, localURL }
}

test('a signed preview fetch must come from the recipient', async (t) => {
  const { recipientKey, publicURL, localURL } = await previewFixture(t)
  const stranger = await fetch(localURL, { headers: { authorization: nip98(generateSecretKey(), publicURL) } })
  assert.equal(stranger.status, 404)
  const recipient = await fetch(localURL, { headers: { authorization: nip98(recipientKey, publicURL) } })
  assert.equal(recipient.status, 200)
})

test('unsigned preview fetches are refused once signatures are required', async (t) => {
  const { recipientKey, publicURL, localURL } = await previewFixture(t, { requireSignedPreviews: true })
  assert.equal((await fetch(localURL)).status, 401)
  assert.equal((await fetch(localURL, { headers: { authorization: nip98(recipientKey, publicURL) } })).status, 200)
})

function openSocket(port, headers = {}) {
  return new Promise((resolve) => {
    const socket = new WebSocket(`ws://127.0.0.1:${port}`, { headers })
    const closed = new Promise((done) => socket.on('close', (code, reason) => done({ code, reason: reason.toString() })))
    socket.on('error', () => {})
    socket.once('message', () => resolve({ socket, closed }))
    socket.once('close', () => resolve({ socket, closed }))
  })
}

test('the client address comes from the trusted header, and IPv6 is grouped by /64', () => {
  const request = (value) => ({ headers: value === undefined ? {} : { 'cf-connecting-ip': value }, socket: { remoteAddress: '10.0.0.9' } })
  assert.equal(clientAddressKey(request('203.0.113.7'), 'cf-connecting-ip'), '203.0.113.7')
  assert.equal(clientAddressKey(request('2001:db8:1:2:aaaa::1'), 'cf-connecting-ip'), '2001:db8:1:2::/64')
  assert.equal(clientAddressKey(request('2001:0db8:0001:0002:ffff:1:2:3'), 'cf-connecting-ip'), '2001:db8:1:2::/64')
  assert.equal(clientAddressKey(request('2001:db8::7'), 'cf-connecting-ip'), '2001:db8:0:0::/64')
  // Not an address, absent, or no header configured: the socket's own peer.
  assert.equal(clientAddressKey(request('not-an-ip'), 'cf-connecting-ip'), '10.0.0.9')
  assert.equal(clientAddressKey(request(undefined), 'cf-connecting-ip'), '10.0.0.9')
  assert.equal(clientAddressKey(request('203.0.113.7'), null), '10.0.0.9')
})

test('one address cannot hold more than its share of sockets', async (t) => {
  const { port } = await serverForTest(t, {
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me', clientAddressHeader: 'cf-connecting-ip' },
    maxSocketsPerAddress: 2,
  })
  const attacker = { 'cf-connecting-ip': '203.0.113.7' }
  const held = [await openSocket(port, attacker), await openSocket(port, attacker)]
  const refused = await openSocket(port, attacker)
  assert.deepEqual(await refused.closed, { code: 1013, reason: 'too many connections from this address' })

  const other = await openSocket(port, { 'cf-connecting-ip': '198.51.100.4' })
  assert.equal(other.socket.readyState, WebSocket.OPEN, 'another address still gets in')

  // A closed socket gives its address the slot back.
  held[0].socket.close()
  await held[0].closed
  const again = await openSocket(port, attacker)
  assert.equal(again.socket.readyState, WebSocket.OPEN)
  for (const { socket } of [held[1], other, again]) socket.close()
})

test('without a trusted header there is no per-address socket cap, since every peer is the proxy', async (t) => {
  const { port } = await serverForTest(t, { maxSocketsPerAddress: 1 })
  const first = await openSocket(port)
  const second = await openSocket(port)
  assert.equal(second.socket.readyState, WebSocket.OPEN)
  first.socket.close()
  second.socket.close()
})

test('a socket that never answers the challenge is closed, an authenticated one is kept', async (t) => {
  const { port } = await serverForTest(t, { unauthenticatedSocketTimeoutMs: 300 })
  const idle = await openSocket(port)
  const secretKey = generateSecretKey()
  const authed = await connectAndAuthenticate(port, secretKey)
  assert.deepEqual(await idle.closed, { code: 1008, reason: 'auth-required: authenticate sooner' })
  await new Promise((resolve) => setTimeout(resolve, 400))
  assert.equal(authed.readyState, WebSocket.OPEN)
  authed.close()
})

test('an event the relay refuses anyway is refused before its signature is checked', async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-push-server-'))
  const store = new RelayStore({ dataDirectory: directory })
  await store.load()
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store,
    apnsClient: { async send() { return { status: 200, reason: null } } },
    logger: { info() {} },
  })
  const address = await server.start(0)
  t.after(() => server.stop())
  const publisherKey = generateSecretKey()
  const socket = await connectAndAuthenticate(address.port, publisherKey)
  t.after(() => socket.close())

  // Signed, then altered: each would fail its signature check, so a refusal naming anything else
  // shows the cheaper check ran first.
  const forged = (template) => ({ ...finalizeEvent(template, publisherKey), sig: '0'.repeat(128) })
  const refusal = async (event) => {
    socket.send(JSON.stringify(['EVENT', event]))
    return (await nextFrame(socket, (frame) => frame[0] === 'OK' && frame[1] === event.id)).slice(2)
  }
  const now = Math.floor(Date.now() / 1000)
  assert.deepEqual(await refusal(forged({ kind: 1, created_at: now, tags: [], content: 'hi' })),
    [false, 'restricted: only kinds 5, 1059, 1984, 10050, and 30078 are accepted'])
  assert.deepEqual(await refusal(forged({ kind: 1059, created_at: now, tags: [['p', 'e'.repeat(64)]], content: 'opaque' })),
    [false, 'restricted: recipient does not use this relay'])
  assert.deepEqual(await refusal({ ...forged({ kind: 10_050, created_at: now, tags: [], content: '' }), pubkey: 'f'.repeat(64) }),
    [false, 'restricted: kind 10050 author must match authenticated pubkey'])
  assert.deepEqual(await refusal(forged({ kind: 5, created_at: now, tags: [['e', '1'.repeat(64)]], content: 'x'.repeat(17 * 1024) })),
    [false, 'invalid: deletion request is too large'])
  // Whatever passes the cheap checks still needs a valid signature.
  await store.putRegistration('e'.repeat(64), 'phone', { deviceToken: '12'.repeat(32), environment: 'production' })
  assert.deepEqual(await refusal(forged({ kind: 1059, created_at: now, tags: [['p', 'e'.repeat(64)]], content: 'opaque' })),
    [false, 'invalid: event signature is invalid'])
})

test('signed reports are retained for operators only when the auth key received the referenced wrap', async (t) => {
  const directory = await mkdtemp(path.join(tmpdir(), 'taskify-relay-report-'))
  let clock = Math.floor(Date.now() / 1000)
  const store = new RelayStore({ dataDirectory: directory, now: () => clock })
  await store.load()
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store,
    apnsClient: { async send() { throw new Error('Reports must not enqueue push') } },
    logger: { info() {} },
  })
  const { port } = await server.start(0)
  t.after(async () => { await server.stop(); store.close() })
  const recipient = generateSecretKey()
  const otherUser = generateSecretKey()
  const socket = await connectAndAuthenticate(port, recipient)
  t.after(() => socket.close())
  const otherSocket = await connectAndAuthenticate(port, otherUser)
  t.after(() => otherSocket.close())
  const now = Math.floor(Date.now() / 1000)
  const wrap = finalizeEvent({ kind: 1059, created_at: now, tags: [['p', getPublicKey(recipient)]], content: 'opaque' }, generateSecretKey())
  await store.putGiftWrap(wrap, { notify: false })
  const foundWrap = nextFrame(socket, (frame) => frame[0] === 'EVENT' && frame[1] === 'report-wrap')
  socket.send(JSON.stringify(['REQ', 'report-wrap', { kinds: [1059], ids: [wrap.id], '#p': [getPublicKey(recipient)], limit: 1 }]))
  assert.equal((await foundWrap)[2].id, wrap.id)
  socket.send(JSON.stringify(['CLOSE', 'report-wrap']))
  const publish = async (ws, event) => {
    const acknowledged = nextFrame(ws, (frame) => frame[0] === 'OK' && frame[1] === event.id)
    ws.send(JSON.stringify(['EVENT', event]))
    return (await acknowledged).slice(2)
  }
  const tagged = { kind: 1984, created_at: now, tags: [['p', getPublicKey(otherUser)], ['e', wrap.id, 'spam']], content: '' }
  const report = finalizeEvent(tagged, recipient)
  assert.deepEqual(await publish(otherSocket, report), [false, 'restricted: report author must match authenticated pubkey'])
  assert.deepEqual(await publish(otherSocket, finalizeEvent(structuredClone(tagged), otherUser)), [false, 'restricted: the reported wrap is not stored for this account'])
  assert.deepEqual(await publish(socket, { ...report, sig: '0'.repeat(128) }), [false, 'invalid: event signature is invalid'])
  assert.deepEqual(await publish(socket, report), [true, 'saved for operator review'])
  assert.deepEqual(await publish(socket, report), [true, 'duplicate: report already stored'])
  assert.deepEqual(store.reportsForOperator().map((e) => e.id), [report.id])
  assert.deepEqual(store.eventsFor(getPublicKey(recipient)).map((e) => e.id), [wrap.id])
  assert.equal(store.duePushJobs(Number.MAX_SAFE_INTEGER).length, 0)
  const denied = nextFrame(socket, (frame) => frame[0] === 'CLOSED' && frame[1] === 'reports')
  socket.send(JSON.stringify(['REQ', 'reports', { kinds: [1984], ids: [report.id] }]))
  assert.match((await denied)[2], /restricted:/)
  const reopened = new RelayStore({ dataDirectory: directory, now: () => clock })
  await reopened.load()
  try {
    assert.deepEqual(reopened.reportsForOperator().map((e) => e.id), [report.id])
    clock += 30 * 24 * 60 * 60
    assert.deepEqual(reopened.reportsForOperator(), [])
  } finally {
    reopened.close()
  }
})

test('a socket that cannot keep up with its frames is cut off instead of buffering without bound', () => {
  const sent = []
  let terminated = false
  const socket = { readyState: 1, bufferedAmount: 0, send: (text) => sent.push(text), terminate: () => { terminated = true } }
  assert.equal(sendRelayFrame(socket, '["EOSE","a"]', 1_000), true)
  socket.bufferedAmount = 1_001
  assert.equal(sendRelayFrame(socket, '["EOSE","b"]', 1_000), false)
  assert.equal(terminated, true)
  assert.deepEqual(sent, ['["EOSE","a"]'])
  assert.equal(sendRelayFrame({ ...socket, readyState: 3 }, '["EOSE","c"]', 1_000), false, 'a closed socket is skipped')
})

test('only redeemed calls go to call devices, and VoIP registrations never get chat alerts', async t => {
  const store = new RelayStore({ dataDirectory: await mkdtemp(path.join(tmpdir(), 'taskify-call-')) })
  await store.load()
  const recipient = getPublicKey(generateSecretKey())
  const sent = []
  const ticket = 'a'.repeat(64)
  const wake = 'b'.repeat(64)
  const server = createTaskifyPushServer({
    config: { port: 0, publicBaseURL: 'https://push.solife.me', publicRelayURL: 'wss://push.solife.me' },
    store, logger: { info() {} },
    redeemCall: async value => value === ticket ? { recipient, wake } : null,
    pushClient: { async sendCall(device, nonce) { sent.push([device.platform, nonce]); return { status: 200 } } },
  })
  const { port } = await server.start(0)
  t.after(async () => { await server.stop(); store.close() })
  for (const [index, platform] of ['voip', 'ios', 'watchos', 'macos'].entries()) {
    await store.putRegistration(recipient, platform, { deviceToken: String(index).repeat(64), platform, environment: 'production' })
  }
  assert.deepEqual(store.registrationsToNotify(recipient, 'taskify').map(row => row.platform), ['ios', 'watchos', 'macos'])
  const post = value => fetch('http://127.0.0.1:' + port + '/v1/call-wake', { method: 'POST', headers: { authorization: 'Bearer ' + value } })
  assert.equal((await post(wake)).status, 403)
  assert.deepEqual(sent, [])
  assert.equal((await post(ticket)).status, 202)
  assert.deepEqual(sent, [['voip', wake], ['macos', wake]])
})
