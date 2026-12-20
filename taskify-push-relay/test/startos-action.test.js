import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'

const configureActionURL = new URL(
  '../startos/actions/configureAPNs.ts',
  import.meta.url,
)

test('StartOS APNs action accepts PEM text without the broken file-upload value', async () => {
  const source = await readFile(configureActionURL, 'utf8')

  assert.match(source, /privateKey:\s*Value\.text\(\{/)
  assert.match(source, /masked:\s*true/)
  assert.doesNotMatch(source, /privateKeyFile:\s*Value\.file\(/)
  assert.doesNotMatch(source, /input\.privateKeyFile\.path/)
})

test('StartOS APNs action migrates old config to an independently editable Mac topic', async () => {
  const source = await readFile(configureActionURL, 'utf8')
  const model = await readFile(new URL('../startos/fileModels/apns.json.ts', import.meta.url), 'utf8')

  assert.match(model, /macTopic:\s*z\.string\(\)\.optional\(\)/)
  assert.match(source, /macTopic:\s*Value\.text\(\{/)
  assert.match(source, /current\.macTopic\s*\?\?\s*'solife\.me\.Taskify\.Mac'/)
  assert.match(source, /macTopic,\s*\n\s*snapstrTopic,/)
})

test('StartOS package pins the published multi-architecture relay image', async () => {
  const manifest = await readFile(
    new URL('../startos/manifest/index.ts', import.meta.url),
    'utf8',
  )

  assert.match(
    manifest,
    /dockerTag:\s*'ghcr\.io\/solife-me\/taskify-push-relay:0\.6\.1'/,
  )
  assert.match(manifest, /arch:\s*\['x86_64',\s*'aarch64'\]/)
  assert.doesNotMatch(manifest, /dockerBuild/)
})

test('voice configuration stays out of the main data volume and push interface', async () => {
  const load = name => readFile(new URL('../startos/' + name, import.meta.url), 'utf8')
  const action = await load('actions/configureVoice.ts')
  const daemon = await load('main.ts')
  const interfaces = await load('interfaces.ts')
  assert.match(action, /secret: Value.text\(\{[^}]*masked: true/)
  assert.match(action, /base: sdk.volumes.voice/)
  assert.match(daemon, /volume: sdk\.volumes\.voice/)
  assert.match(daemon, /src\/voice-main.js/)
  assert.match(action, /mode: Value.select/)
  assert.match(action, /default: 'allowlist'/)
  assert.match(daemon, /settings.mode !== 'open' && !settings.bots.length/)
  assert.match(interfaces, /MultiHost.of\(effects, 'voice'\)/)
  assert.match(interfaces, /MultiHost.of\(effects, 'relay'\)/)
})
