import { voiceConfig } from './actions/configureVoice'
import { i18n } from './i18n'
import { sdk } from './sdk'
import { apnsConfigPath, dataDirectory, relayPort, voicePort } from './utils'

export const main = sdk.setupMain(async ({ effects }) => {
  console.info(i18n('Starting Taskify Push Relay'))
  const subcontainer = await sdk.SubContainer.of(
    effects,
    { imageId: 'main' },
    sdk.Mounts.of().mountVolume({
      volume: sdk.volumes.main,
      subpath: null,
      mountpoint: dataDirectory,
      readonly: false,
    }),
    'taskify-push-relay',
  )

  // StartOS mounts the volume root-owned on every start; the relay runs as the image's `node` user.
  const push = sdk.Daemons.of(effects)
    .addOneshot('chown', {
      subcontainer,
      exec: {
        command: ['chown', '-R', 'node:node', dataDirectory],
        user: 'root',
      },
      requires: [],
    })
    .addDaemon('relay', {
      subcontainer,
      exec: {
        command: ['node', 'src/main.js'],
        cwd: '/app',
        env: {
          NODE_ENV: 'production',
          PORT: String(relayPort),
          DATA_DIR: dataDirectory,
          APNS_CONFIG_PATH: apnsConfigPath,
          PUBLIC_BASE_URL: 'https://push.solife.me',
          PUBLIC_RELAY_URL: 'wss://push.solife.me',
          // push.solife.me reaches this service through a Cloudflare tunnel, so every connection's
          // peer is the connector; Cloudflare supplies the client's address in this header.
          CLIENT_ADDRESS_HEADER: 'cf-connecting-ip',
        },
        sigtermTimeout: 30_000,
      },
      ready: {
        display: i18n('Push Relay'),
        fn: () =>
          sdk.healthCheck.checkPortListening(effects, relayPort, {
            successMessage: i18n('Taskify Push Relay is listening'),
            errorMessage: i18n('Waiting for Taskify Push Relay'),
          }),
        gracePeriod: 15_000,
      },
      requires: ['chown'],
    })

  const settings = await voiceConfig.read().const(effects)
  if (!settings || (settings.mode !== 'open' && !settings.bots.length))
    return push
  const voice = await sdk.SubContainer.of(
    effects,
    { imageId: 'main' },
    sdk.Mounts.of().mountVolume({
      volume: sdk.volumes.voice,
      subpath: null,
      mountpoint: '/voice',
      readonly: false,
    }),
    'taskify-voice',
  )
  return push
    .addOneshot('voice-owner', {
      subcontainer: voice,
      exec: {
        command: ['chown', 'node:node', '/voice/config.json'],
        user: 'root',
      },
      requires: [],
    })
    .addDaemon('voice', {
      subcontainer: voice,
      exec: {
        command: ['node', 'src/voice-main.js'],
        cwd: '/app',
        env: { PORT: String(voicePort) },
        sigtermTimeout: 5000,
      },
      ready: {
        display: i18n('Voice signaling'),
        fn: () =>
          sdk.healthCheck.checkPortListening(effects, voicePort, {
            successMessage: i18n('Voice signaling is listening'),
            errorMessage: i18n('Waiting for voice signaling'),
          }),
        gracePeriod: 15000,
      },
      requires: ['voice-owner'],
    })
})
