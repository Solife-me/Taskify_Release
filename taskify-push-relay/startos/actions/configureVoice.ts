import { FileHelper, z } from '@start9labs/start-sdk'
import { chmod } from 'node:fs/promises'
import { sdk } from '../sdk'
import { i18n } from '../i18n'

const config = z.looseObject({
  mode: z.enum(['allowlist', 'open']).default('allowlist'),
  endpoint: z.string().regex(/^wss:\/\/[a-z0-9.-]+(:[0-9]{1,5})?\/v1$/),
  bots: z.array(z.string().regex(/^[a-f0-9]{64}$/)),
  urls: z
    .array(
      z
        .string()
        .regex(
          /^(stun|turns?):[a-z0-9.-]+(:[0-9]{1,5})?(\?transport=(udp|tcp))?$/,
        ),
    )
    .max(8),
  secret: z.string(),
})

export const voiceConfig = FileHelper.json(
  { base: sdk.volumes.voice, subpath: 'config.json' },
  config,
)

const { InputSpec, Value } = sdk
const fields = InputSpec.of({
  endpoint: Value.text({
    name: i18n('Signaling endpoint'),
    description: i18n('Enter the public WSS URL ending in /v1.'),
    default: 'wss://voice.solife.me/v1',
    required: true,
    masked: false,
    maxLength: 96,
    placeholder: 'wss://voice.solife.me/v1',
  }),
  mode: Value.select({
    name: i18n('Bot registration'),
    description: i18n(
      'Open permits any NIP-42 authenticated key to register and use TURN bandwidth.',
    ),
    default: 'allowlist',
    values: { allowlist: i18n('Allowlist'), open: i18n('Open') },
  }),
  bots: Value.text({
    name: i18n('Allowed bot keys'),
    description: i18n(
      'Allowlist only. Enter comma-separated hex keys or leave empty to disable calls.',
    ),
    default: null,
    required: false,
    masked: false,
    maxLength: 4096,
    placeholder: '',
  }),
  urls: Value.text({
    name: i18n('ICE servers'),
    description: i18n('Comma-separated STUN and TURN URLs.'),
    default: null,
    required: false,
    masked: false,
    maxLength: 1024,
    placeholder: 'stun:turn.example.org:3478,turn:turn.example.org:3478',
  }),
  secret: Value.text({
    name: i18n('TURN REST secret'),
    description: i18n('Shared with coturn. Required when TURN is configured.'),
    default: null,
    required: false,
    masked: true,
    maxLength: 512,
    placeholder: '',
  }),
})
const list = (value?: string | null) =>
  (value ?? '')
    .split(',')
    .map((item) => item.trim())
    .filter(Boolean)

export const configureVoice = sdk.Action.withInput(
  'configure-voice',
  {
    name: i18n('Configure voice calls'),
    description: i18n('Require NIP-42 authentication for bot registration.'),
    warning: i18n('Keep the TURN secret and backups private.'),
    allowedStatuses: 'any',
    group: null,
    visibility: 'enabled',
  },
  fields,
  async () => {
    const previous = await voiceConfig.read().once()
    if (!previous) return {}
    return {
      ...previous,
      bots: previous.bots.join(',') || null,
      urls: previous.urls.join(',') || null,
      secret: previous.secret || null,
    }
  },
  async ({ effects, input }) => {
    const value = config.parse({
      mode: input.mode,
      bots: list(input.bots),
      urls: list(input.urls),
      endpoint: input.endpoint,
      secret: input.secret?.trim() ?? '',
    })
    if (new URL(value.endpoint).origin + '/v1' !== value.endpoint)
      throw Error('Invalid voice endpoint')
    if (
      value.urls.some((url) => url.startsWith('turn')) &&
      value.secret.length < 16
    ) {
      throw Error('TURN requires a shared secret of at least 16 characters')
    }
    await voiceConfig.write(effects, value)
    await chmod(voiceConfig.path, 0o600)
  },
)
