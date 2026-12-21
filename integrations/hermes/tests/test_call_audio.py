"""Deterministic call playback, noise, and loopback Ollama wire tests."""
import asyncio
from array import array
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    import voice
except ImportError:
    voice = None


@unittest.skipUnless(voice, "Install the voice extras")
class CallAudioTests(unittest.IsolatedAsyncioTestCase):
    def call(self, media):
        service = SimpleNamespace(media=media, allowed=lambda _: True, dispatch=AsyncMock())
        call = voice.Call(service, "owner", "call")
        call.turn = voice.Turn(call)
        self.addAsyncCleanup(call.close)
        return call

    def test_noise_bursts_during_playback_and_deliberate_speech(self):
        gate = voice.SpeechGate()
        # Even if the VAD calls every frame speech, quiet noise and 100 ms
        # clicks must not pause playback or trigger STT.
        gate.vad = SimpleNamespace(is_speech=lambda *_: True)
        loud = array("h", [2000, -2000] * 160).tobytes()
        quiet = array("h", [210, -210] * 160).tobytes()
        for _ in range(13):
            for data in [loud] * 5 + [quiet] * 25:
                self.assertIsNone(gate.feed(data, True))
                self.assertIsNone(gate.token)
        for _ in range(11):
            gate.feed(loud, True)
        self.assertIsNotNone(gate.token)
        for _ in range(30):
            clip = gate.feed(bytes(640), True)
        self.assertIn(loud * 11, clip[1])

    async def test_false_interrupt_preserves_queued_audio_and_current_task(self):
        media = SimpleNamespace(transcribe=lambda path: SimpleNamespace(text=" "))
        call = self.call(media)
        original = call.turn
        worker = call.worker = asyncio.create_task(asyncio.sleep(60))
        await original.write(bytes([1, 1]) * 960, 48000)
        marker = call.out.hold = object()
        call.out.hold_until = float("inf")
        call.clips.append((marker, bytes(640)))
        await call.out.recv()
        self.assertEqual(call.out.queue.qsize(), 1)
        await call.recognize()
        self.assertIsNone(call.out.hold)
        self.assertTrue(original.active())
        self.assertFalse(worker.done())
        self.assertEqual(bytes((await call.out.recv()).planes[0])[:2], bytes([1, 1]))
        call.service.dispatch.assert_not_awaited()

    async def test_confirmed_interruption_stops_old_reply(self):
        call = self.call(SimpleNamespace(transcribe=lambda path: SimpleNamespace(text="Stop please")))
        old = call.turn
        await old.write(bytes(1920), 48000)
        call.clips.append((object(), bytes(640)))
        await call.recognize()
        await call.worker
        self.assertFalse(old.active())
        self.assertTrue(call.out.queue.empty())
        call.service.dispatch.assert_awaited_once_with("owner", "Stop please")

    async def test_dispatch_failure_does_not_end_audio_or_block_next_request(self):
        call = self.call(SimpleNamespace(transcribe=lambda _: SimpleNamespace(text="again")))
        call.service.dispatch.side_effect = [RuntimeError("gateway busy"), None]
        with self.assertLogs(voice.log, "WARNING"):
            await call.process(call.turn, "first")
        self.assertIsNone(call.end_reason())
        call.clips.append((object(), bytes(640)))
        await call.recognize()
        await call.worker
        call.service.dispatch.assert_awaited_with("owner", "again")
        self.assertTrue(call.turn.active())

    async def test_multiple_messages_do_not_replay_streamed_pcm_or_silence_followup(self):
        spoken = []
        async def stream(text, turn):
            spoken.append(text)
            await turn.write(bytes(9600), 24000)

        call = self.call(SimpleNamespace())
        call.local = SimpleNamespace(stream=stream)
        await call.turn.speak("An update.")
        await call.turn.speak("The answer.")
        await call.turn.speak("The answer.")
        self.assertEqual(spoken, ["An update.", "The answer."])
        call.interrupt()
        call.turn = voice.Turn(call)
        await call.turn.write(bytes(9600), 24000)
        await call.turn.speak("Already streamed.")
        self.assertEqual(len(spoken), 2)

    async def test_transcript_on_local_or_transport_end_is_private_and_once_only(self):
        for enabled, allowed in [(False, True), (True, False), (True, True)]:
            async def deliver(peer, text):
                self.assertIsNone(voice.current.get())
            service = SimpleNamespace(allowed=lambda _: allowed, deliver=AsyncMock(side_effect=deliver))
            call = voice.Call(service, "owner", "id", transcript=enabled)
            call.turn = voice.Turn(call)
            call.record("You", "hello")
            call.record("Hermes", "welcome")
            token = voice.current.set(call.turn)
            try:
                await call.close("WebRTC failed")
                await call.close()
                self.assertIs(voice.current.get(), call.turn)
            finally:
                voice.current.reset(token)
            if enabled and allowed:
                service.deliver.assert_awaited_once_with("owner",
                    "Voice call transcript\n\nYou: hello\n\nHermes: welcome")
            else:
                service.deliver.assert_not_awaited()

    async def test_file_only_provider_speaks_in_phrases(self):
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / "reply.wav")
            with wave.open(path, "wb") as wav:
                wav.setparams((1, 2, 24000, 0, "NONE", ""))
                wav.writeframes(bytes(4800))
            media = SimpleNamespace(synthesize=Mock(return_value=SimpleNamespace(paths=[path])))
            call = self.call(media)
            text = "This is the first sentence. " + "The rest of the reply is being generated now. " * 4
            await call.turn.speak(text)
            parts = [a.args[0] for a in media.synthesize.call_args_list]
            self.assertEqual(parts[0], "This is the first sentence.")
            self.assertEqual(" ".join(parts), text.strip())
            self.assertTrue(call.turn.audible)

    async def test_warmup_is_silent_and_pcm_plays_before_http_response_finishes(self):
        received, finished = [], asyncio.Event()
        async def handler(reader, writer):
            headers = (await reader.readuntil(b"\r\n\r\n")).decode().lower()
            size = int(headers.split("content-length: ")[1].split("\r")[0])
            received.append(json.loads(await reader.readexactly(size)))
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nContent-Length: 4800\r\n\r\n")
            writer.write(bytes([1, 2]) * 1200)
            await writer.drain()
            if len(received) > 1:
                await finished.wait()
            writer.write(bytes(2400))
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        call = self.call(SimpleNamespace(settings=lambda: SimpleNamespace(synthesis_provider="lfm3audio")))
        async with await asyncio.start_server(handler, "127.0.0.1", 0) as server:
            port = server.sockets[0].getsockname()[1]
            with unittest.mock.patch.object(voice.LocalSpeech, "url", f"http://127.0.0.1:{port}/v1/audio/speech"):
                await call.warm()
                self.assertIsNotNone(call.local)
                self.assertTrue(call.out.queue.empty())
                speaking = asyncio.create_task(call.turn.speak("This is the actual reply."))
                try:
                    frame = await asyncio.wait_for(call.out.queue.get(), 3)
                    self.assertEqual(frame.sample_rate, 48000)
                    self.assertFalse(speaking.done())
                    self.assertEqual([r["input"] for r in received], ["Hi.", "This is the actual reply."])
                    self.assertTrue(all(r["response_format"] == "pcm" and r["model"] == "lfm3-audio"
                                        for r in received))
                finally:
                    finished.set()
                    await speaking

    async def test_hangup_cancels_live_http_generation(self):
        call = self.call(SimpleNamespace())
        first = asyncio.Event()
        canceled = asyncio.Event()

        async def stream(text, turn):
            await turn.write(bytes(4800), 24000)
            first.set()
            try:
                await asyncio.Event().wait()
            finally:
                canceled.set()

        call.local = SimpleNamespace(stream=stream)
        task = asyncio.create_task(call.turn.speak("This reply will be interrupted."))
        await asyncio.wait_for(first.wait(), 2)
        await call.close()
        await asyncio.wait_for(task, 2)
        self.assertTrue(canceled.is_set())
        self.assertTrue(call.out.queue.empty())

    async def test_no_replay_after_partial_stream_error(self):
        media = SimpleNamespace(stream_pcm=Mock(), synthesize=Mock())
        call = self.call(media)

        async def stream(text, turn):
            await turn.write(bytes(4800), 24000)
            raise ConnectionError()

        call.local = SimpleNamespace(stream=stream)
        with self.assertLogs(voice.log, "WARNING"), self.assertRaises(ConnectionError):
            await call.turn.speak("A partially delivered answer.")
        media.stream_pcm.assert_not_called()
        media.synthesize.assert_not_called()

    async def test_unavailable_ollama_uses_profile_pcm(self):
        media = SimpleNamespace(settings=lambda: SimpleNamespace(synthesis_provider="lfm3audio"),
                                stream_pcm=lambda text, send: send(bytes(4800), 24000))
        call = self.call(media)
        with unittest.mock.patch.object(voice.LocalSpeech, "prime", side_effect=ConnectionError()), \
                self.assertLogs(voice.log, "WARNING"):
            await call.warm()
        self.assertIsNone(call.local)
        await call.turn.speak("Still available.")
        self.assertTrue(call.turn.audible)

    async def test_model_selection_and_opt_out(self):
        service = SimpleNamespace(media=SimpleNamespace(settings=lambda: SimpleNamespace(
            synthesis_provider="command", voice="test-profile-voice")))
        self.assertIsNone(voice.LocalSpeech.configured(service))
        service.ollama_model = "lfm3-audio:2b"
        local = voice.LocalSpeech.configured(service)
        self.assertEqual(local.model, "lfm3-audio:2b")
        self.assertEqual(local.voice, "test-profile-voice")
        service.ollama_model = "off"
        self.assertIsNone(voice.LocalSpeech.configured(service))

    async def test_call_speed_preserves_tone_pitch_and_webrtc_frame_size(self):
        import math
        for speed in (0.75, 1.0, 1.25, 1.5, 2.0):
            call = self.call(SimpleNamespace())
            call.service.speed = speed
            turn = call.turn = voice.Turn(call)
            pcm = array("h", (int(10000 * math.sin(i * math.tau * 440 / 24000))
                              for i in range(24000))).tobytes()
            for start in range(0, len(pcm), 1001):
                await turn.write(pcm[start:start + 1001], 24000)
            self.assertTrue(turn.audible)
            await turn.push(None)
            output = array("h")
            while not call.out.queue.empty():
                frame = call.out.queue.get_nowait()
                self.assertEqual((frame.samples, frame.sample_rate), (960, 48000))
                output.frombytes(bytes(frame.planes[0])[:1920])
            self.assertAlmostEqual(len(output) / 48000, 1 / speed, delta=.04)
            mid = output[3000:-3000]
            crossings = sum(a < 0 <= b for a, b in zip(mid, mid[1:]))
            self.assertAlmostEqual(crossings * 48000 / len(mid), 440, delta=5)

    def test_speed_settings(self):
        self.assertEqual(voice.playback_speed(None), 1.25)
        self.assertEqual(voice.playback_speed("1.1"), 1.1)
        for invalid in ("NaN", "fast", "-1", "0", "3", "inf"):
            with self.assertLogs(voice.log, "WARNING"):
                self.assertEqual(voice.playback_speed(invalid), 1.25)

    async def test_phonon_is_cpu_only_and_reuses_engine(self):
        import numpy as np
        from contextlib import nullcontext
        engine = SimpleNamespace(sample_rate=24000, stream=Mock(side_effect=lambda *a, **k:
            nullcontext(iter([np.full(4800, 0.1, dtype=np.float32)]))))
        module = SimpleNamespace(TTS=Mock(return_value=engine))
        media = SimpleNamespace(settings=Mock(), stream_pcm=Mock())
        service = voice.VoiceService("wss://voice.example/v1", voice.ns.Keys.generate(),
            media, lambda _: True, None, tts="phonon", phonon_voice="default", speed="1.25")
        with unittest.mock.patch.dict(sys.modules, {"ptts": module}):
            for index in range(2):
                call = voice.Call(service, "peer", str(index))
                await call.warm()
                turn = call.turn = voice.Turn(call)
                await turn.speak("Listen to this.")
                self.assertTrue(turn.audible)
                await call.close()
        module.TTS.assert_called_once_with(lang="en", device="cpu")
        engine.stream.assert_called_with("Listen to this.", voice="default")
        media.settings.assert_not_called()
        media.stream_pcm.assert_not_called()
