"""Run from the repository with the voice extras installed and push-relay dependencies built."""
import asyncio
from array import array
import json
import math
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import taskify_commands

try:
    import voice
    import nostr_sdk as ns
    from aiortc import RTCPeerConnection, RTCConfiguration, RTCSessionDescription
    from websockets.asyncio.client import connect
except ImportError:
    voice = None

URL = "wss://voice.example/v1"


class GrantTests(unittest.TestCase):
    def test_private_capability(self):
        peers = [(role, role) for role in ("owner", "family", "friend")]
        tags = taskify_commands.command_grants_tag([], peers, lambda *_: True,
                                                  lambda _, payload: payload, (), [], voice=URL)
        self.assertEqual([json.loads(g).get("voice") for g in tags[2:]], [URL, URL, None])


@unittest.skipUnless(voice, "Install the voice extras")
class VoiceTests(unittest.IsolatedAsyncioTestCase):
    async def test_interruption(self):
        call = voice.Call(SimpleNamespace(allowed=lambda _: True), "peer", "id")
        turn = call.turn = voice.Turn(call)
        await turn.write(bytes(1920), 48000)
        self.assertTrue(turn.audible)
        call.interrupt()
        await turn.write(bytes(1920), 48000)
        self.assertTrue(call.out.queue.empty())
        await call.close()

    async def test_denied_registration_never_advertises_voice(self):
        changes = []
        service = voice.VoiceService(URL, ns.Keys.generate(), None, None, None,
                                     on_registration_change=lambda: changes.append(service.registered))
        replies = iter([{"type": "challenge", "challenge": "1" * 64}, ["AUTH", "2" * 64]])

        class Denied:
            async def send(self, data):
                self.last = json.loads(data)

            async def recv(self):
                if isinstance(getattr(self, "last", None), list):
                    return json.dumps(["OK", self.last[1]["id"], False, "restricted"])
                return json.dumps(next(replies))

        with self.assertRaisesRegex(voice.RegistrationError, "NIP-42 rejected"):
            await service.session(Denied())
        self.assertFalse(service.registered)
        self.assertEqual(changes, [])

    async def test_webrtc(self):
        await self.loopback("allowlist")

    async def test_open_webrtc(self):
        await self.loopback("open")

    async def loopback(self, mode):
        """Real loopback signaling, Opus, VAD and reply PCM. Only the models are simulated."""
        bot, user = ns.Keys.generate(), ns.Keys.generate()
        botkey, account = bot.public_key().to_hex(), user.public_key().to_hex()
        folder = Path(__file__).resolve().parents[3] / "push-relay"
        if not (folder / "node_modules/ws").exists():
            self.skipTest("Install push-relay dependencies")
        relay = await asyncio.create_subprocess_exec("node", "--input-type=module", "-e", """
          import { createVoiceServer } from './src/voice.js'
          const server = createVoiceServer({
            mode: process.argv[3], bots: process.argv[3] === 'open' ? [] : [process.argv[1]],
            endpoint: process.argv[2]
          })
          server.listen(0,'127.0.0.1',()=>console.log(server.address().port))
        """, botkey, URL, mode, cwd=folder, stdout=asyncio.subprocess.PIPE)
        self.addAsyncCleanup(relay.wait)
        self.addCleanup(relay.terminate)
        local = f"ws://127.0.0.1:{int(await relay.stdout.readline())}/v1"
        incoming = []

        def transcribe(path):
            with wave.open(path) as f:
                self.assertEqual(f.getframerate(), 16000)
                self.assertGreater(f.getnframes(), 1600)
            return SimpleNamespace(text="hello")

        def tone(rate, n):
            return array("h", (int(12000 * math.sin(i * math.tau * 440 / rate)) for i in range(n))).tobytes()

        async def dispatch(peer, text):
            incoming.append((peer, text))
            await voice.current.get().speak("welcome")

        media = SimpleNamespace(transcribe=transcribe, stream_pcm=lambda text, receive: receive(tone(24000, 9600), 24000))
        transcript = asyncio.get_running_loop().create_future()

        async def deliver(peer, text):
            transcript.set_result((peer, text))

        changes = []
        service = voice.VoiceService(URL, bot, media, lambda peer: peer == account, dispatch, deliver,
                                     on_registration_change=lambda: changes.append(service.registered))
        self.assertFalse(service.registered)
        pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))
        self.addAsyncCleanup(pc.close)
        source = voice.Playout()
        pc.addTrack(source)
        async with asyncio.timeout(16), connect(local) as botws, connect(local) as client:
            ready = asyncio.Event()

            class BotSocket:
                send = botws.send

                async def recv(self):
                    data = await botws.recv()
                    if json.loads(data) == {"type": "registered"}:
                        ready.set()
                    return data

            session = asyncio.create_task(service.session(BotSocket()))
            try:
                await ready.wait()
                self.assertEqual(changes, [True])
                challenge = json.loads(await client.recv())["challenge"]
                params = dict(id="c" * 64, to=botkey, challenge=challenge, endpoint=URL)
                await client.send(voice.signed(user, dict(params, op="call", transcript="yes")))
                accept = json.loads(await client.recv())["event"]
                self.assertEqual(voice.verified(accept, URL, account)[0], botkey)
                await pc.setLocalDescription(await pc.createOffer())
                await client.send(voice.signed(user, dict(params, op="offer", accept=accept["id"],
                                                         sdp=pc.localDescription.sdp)))
                answer = json.loads(await client.recv())["event"]
                author, msg = voice.verified(answer, URL, account)
                self.assertEqual((author, msg["accept"]), (botkey, accept["id"]))
                await pc.setRemoteDescription(RTCSessionDescription(type="answer", sdp=msg["sdp"]))
                track = pc.getReceivers()[0].track
                for _ in range(5):
                    await track.recv()
                for _ in range(25):
                    frame = voice.av.AudioFrame(format="s16", layout="mono", samples=960)
                    frame.sample_rate = 48000
                    frame.planes[0].update(tone(48000, 960))
                    source.queue.put_nowait(frame)
                while True:
                    frame = await track.recv()
                    if max(array("h", bytes(frame.planes[0])[:frame.samples*2])) > 1000:
                        break
                self.assertEqual(incoming, [(account, "hello")])
                await client.close()
                self.assertEqual(await transcript, (account, "Voice call transcript\n\nYou: hello"))
            finally:
                session.cancel()
                try:
                    await session
                except asyncio.CancelledError:
                    pass
            self.assertEqual(changes, [True, False])
