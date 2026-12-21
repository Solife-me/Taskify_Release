"""Optional live calls. Only the call's own gateway turn may write its audio."""
import asyncio
from collections import deque
import contextvars
from fractions import Fraction
from itertools import chain
import json
import logging
import math
import re
import tempfile
import threading
import time
import wave

import av
import nostr_sdk as ns
import webrtcvad
from aiortc import AudioStreamTrack, RTCConfiguration, RTCIceServer, RTCPeerConnection, RTCSessionDescription
from websockets.asyncio.client import connect

log = logging.getLogger(__name__)
current = contextvars.ContextVar("taskify_voice_turn", default=None)
HEX = re.compile("[0-9a-f]{64}")


def signed(keys, content):
    builder = ns.EventBuilder(ns.Kind(20078), json.dumps(content, separators=(",", ":")))
    return sign_builder(keys, builder)


def sign_builder(keys, builder):
    if hasattr(builder, "finalize_unsigned"):
        event = builder.finalize_unsigned(keys.public_key()).sign(keys)
    else:
        event = builder.sign_with_keys(keys)
    return event.as_json()


def verified(raw, endpoint, recipient):
    event = ns.Event.from_json(json.dumps(raw))
    if not event.verify() or raw["kind"] != 20078 or abs(time.time() - raw["created_at"]) > 60:
        raise ValueError("invalid call signature")
    msg = json.loads(event.content())
    if msg["to"] != recipient or msg["endpoint"] != endpoint or not HEX.fullmatch(msg["id"]):
        raise ValueError("wrong call target")
    return event.author().to_hex(), msg


class SpeechGate:
    """20 ms frames. Require sustained speech above the ambient noise floor."""
    def __init__(self):
        self.vad = webrtcvad.Vad(2)
        self.floor = 50.0
        self.recent = deque(maxlen=14)
        self.lead = deque(maxlen=20)
        self.frames = []
        self.silence = 0
        self.token = None

    def feed(self, data, playing):
        samples = memoryview(data).cast("h")
        rms = math.sqrt(sum(x * x for x in samples) / len(samples))
        voiced = self.vad.is_speech(data, 16000)
        if not voiced and not playing:
            self.floor = .96 * self.floor + .04 * min(rms, 350)
        threshold = max(120, self.floor * 2.5)
        if playing and not self.frames:
            threshold = max(300, self.floor * 3.5)
        talking = voiced and rms >= threshold
        if not self.frames:
            self.lead.append(data)
            self.recent.append(talking)
            # Allow a couple of short gaps, but never trigger on an 80 ms click.
            window, required = (14, 11) if playing else (8, 6)
            if not talking or sum(list(self.recent)[-window:]) < required:
                return None
            self.frames = list(self.lead)
            self.lead.clear()
            self.recent.clear()
            self.token = object()
            self.silence = 0
            return None
        self.frames.append(data)
        self.silence = 0 if talking else self.silence + 1
        if self.silence < 30 and len(self.frames) < 1500:
            return None
        clip = self.token, b"".join(self.frames)
        self.frames = []
        self.token = None
        return clip


class Playout(AudioStreamTrack):
    """Paced mono PCM with at most two seconds of pending audio."""
    def __init__(self):
        super().__init__()
        self.queue = asyncio.Queue(100)
        self.pts = 0
        self.tick = 0
        self.hold = None
        self.hold_until = 0

    def clear(self):
        while not self.queue.empty():
            self.queue.get_nowait()

    async def recv(self):
        self.tick = max(self.tick + .02, time.monotonic())
        await asyncio.sleep(max(0, self.tick - time.monotonic()))
        paused = self.hold is not None and time.monotonic() < self.hold_until
        frame = self.queue.get_nowait() if not paused and not self.queue.empty() else av.AudioFrame(
            format="s16", layout="mono", samples=960)
        if not frame.sample_rate:
            frame.planes[0].update(bytes(frame.planes[0].buffer_size))
        frame.sample_rate = 48000
        frame.time_base = Fraction(1, 48000)
        frame.pts = self.pts
        self.pts += frame.samples
        return frame


def phrases(text, first=64, later=112):
    """Prefer punctuation, then word boundaries. Never split a word."""
    text = text.strip()
    limit = first
    while len(text) > limit:
        cuts = [m.start() for m in re.finditer(r'(?<=[.!?,;:])\s+', text[:limit + 1]) if m.start() >= 20]
        end = cuts[0] if cuts else text.rfind(" ", 0, limit + 1)
        if end < 1:
            end = text.find(" ", limit)
            if end < 1:
                break
        yield text[:end]
        text = text[end:].lstrip()
        limit = later
    if text:
        yield text


class LocalSpeech:
    """Call-only Ollama path. Never forward a prompt off the loopback interface."""
    url = "http://127.0.0.1:11434/v1/audio/speech"

    def __init__(self, model, voice):
        self.model = model
        self.voice = voice

    @classmethod
    def configured(cls, service):
        model = getattr(service, "ollama_model", "").strip()
        if model.lower() == "off":
            return None
        try:
            settings = service.media.settings()
        except AttributeError:
            settings = None
        provider = re.sub(r"[^a-z0-9]", "", (getattr(settings, "synthesis_provider", "") or "").lower())
        if not model:
            if provider not in ("lfm3audio", "ollama", "ollamalfm3audio", "lfm3audioollama"):
                return None
            model = "lfm3-audio"
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}", model) or model.endswith(("-cloud", ":cloud")):
            raise ValueError("Invalid local model tag")
        return cls(model, getattr(service, "ollama_voice", None) or getattr(settings, "voice", None))

    async def prime(self):
        import httpx
        try:
            await self.stream("Hi.")
        except httpx.HTTPStatusError as exc:
            if exc.response.status_code != 404 or self.model != "lfm3-audio":
                raise
            # Some local installations use the unhyphenated model alias.
            self.model = "lfm3audio"
            await self.stream("Hi.")

    async def stream(self, text, turn=None):
        import httpx
        # A short discarded utterance also primes the speech decoder on models
        # without the general-purpose /api/generate preload route.
        payload = {"model": self.model, "input": text, "response_format": "pcm"}
        if self.voice:
            payload["voice"] = self.voice
        async with httpx.AsyncClient(trust_env=False, timeout=httpx.Timeout(30, connect=2)) as client:
            async with client.stream("POST", self.url, json=payload) as response:
                response.raise_for_status()
                if response.headers.get("content-type", "").split(";")[0].lower() != "audio/pcm":
                    raise ValueError("Expected Ollama PCM")
                count = 0
                async for data in response.aiter_bytes():
                    count += len(data)
                    if count > 16 * 1024 * 1024:
                        raise ValueError("Ollama audio too long")
                    if turn is not None:
                        if not turn.active():
                            return
                        await turn.write(data, 24000)
                if count < 2 or count % 2:
                    raise ValueError("Incomplete Ollama audio")


def playback_speed(value):
    if value is None or value == "":
        return 1.25
    try:
        speed = float(value)
        if 0.75 <= speed <= 2:
            return speed
    except (ValueError, TypeError):
        pass
    log.warning("Invalid NOSTR_DM_VOICE_SPEED, using 1.25 (range 0.75 to 2.0)")
    return 1.25


def tempo_graph(speed):
    """Adjust duration without changing pitch or the 48 kHz WebRTC clock."""
    if speed == 1:
        return None
    graph = av.filter.Graph()
    source = graph.add_abuffer(sample_rate=48000, format="s16", layout="mono",
                               time_base=Fraction(1, 48000))
    tempo = graph.add("atempo", str(speed))
    frames = graph.add("asetnsamples", "n=960:p=1")
    source.link_to(tempo)
    tempo.link_to(frames)
    frames.link_to(graph.add("abuffersink"))
    graph.configure()
    return graph


class PhononSpeech:
    """One CPU model per voice service, shared across calls on the profile."""
    def __init__(self, voice):
        self.voice = voice or None
        self.engine = None
        self.lock = threading.Lock()

    def _load(self):
        import ptts
        with self.lock:
            if self.engine is None:
                self.engine = ptts.TTS(lang="en", device="cpu")

    async def prime(self):
        await asyncio.to_thread(self._load)

    async def stream(self, text, turn):
        receive = turn.pcm_receiver()

        def generate():
            import numpy as np
            # The context manager stops the decoder after an interruption.
            with self.lock:
                if not turn.active():
                    return
                with self.engine.stream(text, voice=self.voice) as chunks:
                    for samples in chunks:
                        pcm = np.clip(samples * 32768, -32768, 32767).astype("<i2")
                        if not receive(pcm.tobytes(), self.engine.sample_rate):
                            break
        await asyncio.to_thread(generate)


class Turn:
    def __init__(self, call):
        self.call = call
        self.audible = False
        self.aborted = False
        self.stream_task = None
        self.speech_start = None
        self.playback_lock = asyncio.Lock()
        self.last_spoken = None
        self.reset_audio()

    def reset_audio(self):
        self.resampler = av.AudioResampler(format="s16", layout="mono", rate=48000, frame_size=960)
        self.tempo = tempo_graph(getattr(self.call.service, "speed", 1.0))
        self.pending = b""

    def active(self):
        return self.call.turn is self and not self.aborted and not self.call.closed

    async def write(self, chunk, rate):
        if not self.active():
            return
        chunk = self.pending + chunk
        size = len(chunk) // 2
        self.pending = chunk[size * 2:]
        if size:
            frame = av.AudioFrame(format="s16", layout="mono", samples=size)
            frame.sample_rate = rate
            frame.planes[0].update(chunk[:size * 2])
            await self.push(frame)

    def output_frames(self, frame):
        converted = self.resampler.resample(frame)
        if self.tempo is None:
            yield from converted
            return
        for item in chain(converted, (None,) if frame is None else ()):
            self.tempo.push(item)
            while True:
                try:
                    yield self.tempo.pull()
                except (av.error.BlockingIOError, av.error.EOFError):
                    break

    async def push(self, frame):
        for item in self.output_frames(frame):
            while self.active() and self.call.out.queue.full():
                await asyncio.sleep(.01)
            if not self.active():
                return
            self.call.out.queue.put_nowait(item)
            if not self.audible and self.speech_start is not None:
                log.info("First call audio queued in %.2fs", time.monotonic() - self.speech_start)
            self.audible = True

    def pcm_receiver(self):
        loop = asyncio.get_running_loop()

        def receive(chunk, rate):
            if not self.active():
                return False
            asyncio.run_coroutine_threadsafe(self.write(chunk, rate), loop).result(timeout=45)
            return self.active()

        return receive

    async def speak(self, text):
        # Multiple sends can belong to a single gateway row. Only native PCM
        # already streamed for the answer or a duplicate send should silence it.
        async with self.playback_lock:
            if not self.active() or self.last_spoken == text:
                return
            if self.last_spoken is None and self.audible:
                return
            if self.last_spoken is not None:
                # The previous message flushed its resampler and tempo filter.
                self.reset_audio()
                self.audible = False
            self.last_spoken = text
            await self._speak(text)

    async def _speak(self, text):
        self.speech_start = time.monotonic()
        if self.call.warmup:
            try:
                await asyncio.shield(self.call.warmup)
            except asyncio.CancelledError:
                if self.active() or asyncio.current_task().cancelling():
                    raise
                return
        if not self.active() or self.audible:
            return
        if self.call.local:
            try:
                try:
                    from speech.synthesis.text_normalize import prepare_spoken_text
                except ImportError:
                    # Older Hermes versions expose media but not this helper.
                    spoken = re.sub(r"<think>.*?(?:</think>|$)", "", text, flags=re.S | re.I).strip()
                else:
                    spoken = prepare_spoken_text(text, max_chars=None)
                if not spoken:
                    return
                for part in phrases(spoken, 96, 320):
                    if not self.active():
                        return
                    self.stream_task = asyncio.create_task(self.call.local.stream(part, self))
                    await self.stream_task
                await self.push(None)
                return
            except asyncio.CancelledError:
                if not self.aborted or asyncio.current_task().cancelling():
                    raise
                return
            except Exception as exc:
                log.warning("Local call stream failed (%s)", type(exc).__name__)
                # Never replay a partial answer or splice two sample rates.
                if not self.active():
                    return
                if self.audible or isinstance(self.call.local, PhononSpeech):
                    raise  # Don't replay partial speech or switch away from CPU mode.
                self.reset_audio()
            finally:
                self.stream_task = None

        # Preserve Hermes's native PCM provider when configured. File-only
        # backends synthesize phrases in order while WebRTC drains the queue.
        if getattr(self.call.service, "phonon", None):
            raise RuntimeError("Phonon CPU unavailable")
        receive = self.pcm_receiver()

        def synthesize():
            media = self.call.service.media
            stream = getattr(media, "stream_pcm", None)
            if stream and (stream(text, receive) or self.audible or not self.active()):
                return
            for part in phrases(text):
                if not self.active():
                    return
                for path in media.synthesize(part).paths:
                    with av.open(str(path)) as source:
                        converter = av.AudioResampler(format="s16", layout="mono", rate=48000)
                        for frame in chain(source.decode(audio=0), (None,)):
                            for pcm in converter.resample(frame):
                                if not receive(bytes(pcm.planes[0])[:pcm.samples * 2], 48000):
                                    return

        await asyncio.to_thread(synthesize)
        if self.active():
            await self.push(None)


def transcribe(media, pcm):
    with tempfile.NamedTemporaryFile(suffix=".wav") as file:
        with wave.open(file.name, "wb") as audio:
            audio.setparams((1, 2, 16000, 0, "NONE", ""))
            audio.writeframes(pcm)
        return media.transcribe(file.name).text.strip()


class Call:
    def __init__(self, service, peer, call_id, transcript=False):
        self.service, self.peer, self.id = service, peer, call_id
        self.out = Playout()
        self.pc = self.turn = self.reader = self.worker = None
        self.ice = []
        self.local = self.warmup = None
        self.recognizer = None
        self.clips = deque(maxlen=2)
        self.closed = False
        self.started = time.monotonic()
        self.transcript = [] if transcript else None
        self.length = 0

    async def warm(self):
        try:
            local = getattr(self.service, "phonon", None)
            if local is None:
                local = await asyncio.wait_for(asyncio.to_thread(LocalSpeech.configured, self.service), 3)
            if not local or self.closed or not self.allowed():
                return
            started = time.monotonic()
            await asyncio.wait_for(local.prime(), timeout=60 if isinstance(local, PhononSpeech) else 20)
            self.local = local
            log.info("%s call speech ready in %.2fs at %.2fx",
                     "Phonon CPU" if isinstance(local, PhononSpeech) else "Ollama",
                     time.monotonic() - started, getattr(self.service, "speed", 1.0))
        except Exception as exc:
            if getattr(self.service, "phonon", None):
                log.warning("Phonon CPU unavailable (%s), using text replies", type(exc).__name__)
                return
            code = getattr(getattr(exc, "response", None), "status_code", None)
            log.warning("Ollama warm-up failed (%s), using profile TTS", code or type(exc).__name__)

    def record(self, label, text):
        if self.transcript is not None and self.length < 12000:
            line = (label + ": " + text)[:12000 - self.length]
            self.transcript.append(line)
            self.length += len(line) + 2

    def allowed(self):
        return not self.closed and self.service.allowed(self.peer)

    def interrupt(self):
        if self.turn:
            self.turn.aborted = True
            if self.turn.stream_task:
                self.turn.stream_task.cancel()
        self.out.clear()

    def end_reason(self):
        if not self.allowed():
            return "access revoked"
        if self.reader and self.reader.done():
            error = None if self.reader.cancelled() else self.reader.exception()
            return "audio input ended" + (f" ({type(error).__name__})" if error else "")
        if self.pc and self.pc.connectionState in ("failed", "closed"):
            return "WebRTC " + self.pc.connectionState
        return None

    async def close(self, reason="session disconnected"):
        if self.closed:
            return
        self.closed = True
        log.info("Voice call ended after %.1fs (%s)", time.monotonic() - self.started, reason)
        self.interrupt()
        self.clips.clear()
        tasks = [task for task in (self.reader, self.recognizer, self.worker, self.warmup) if task]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.out.stop()
        try:
            if self.pc:
                await self.pc.close()
        finally:
            await self._deliver_transcript()

    async def _deliver_transcript(self):
        lines, self.transcript = self.transcript, None
        deliver = getattr(self.service, "deliver", None)
        if not lines or not deliver or not self.service.allowed(self.peer):
            return
        # A call can end from inside a voice task. Always use ordinary DM
        # delivery (including its persistent retry queue), never speech.
        token = current.set(None)
        try:
            result = await deliver(self.peer, "Voice call transcript\n\n" + "\n\n".join(lines))
            if getattr(result, "success", True) is False:
                log.warning("Voice transcript delivery unconfirmed, check DM delivery queue")
        except Exception as exc:
            log.warning("Voice transcript delivery failed (%s)", type(exc).__name__)
        finally:
            current.reset(token)

    async def answer(self, sdp):
        if self.pc or not self.allowed() or not re.search(r"^a=fingerprint:sha-256 ", sdp, re.M | re.I):
            raise ValueError("invalid offer")
        if re.findall(r"^m=(\w+)", sdp, re.M) != ["audio"]:
            raise ValueError("expected one audio track")
        pc = self.pc = RTCPeerConnection(RTCConfiguration(iceServers=[
            RTCIceServer(**server) for server in self.ice
        ]))
        pc.addTrack(self.out)

        @pc.on("track")
        def track_received(track):
            self.reader = asyncio.create_task(self.listen(track))

        await pc.setRemoteDescription(RTCSessionDescription(type="offer", sdp=sdp))
        await pc.setLocalDescription(await pc.createAnswer())
        return pc.localDescription.sdp

    async def listen(self, track):
        gate = SpeechGate()
        resample = av.AudioResampler(format="s16", layout="mono", rate=16000, frame_size=320)
        while not self.closed:
            for frame in resample.resample(await track.recv()):
                data = bytes(frame.planes[0])[:640]
                clip = gate.feed(data, not self.out.queue.empty())
                if gate.token and gate.token is not self.out.hold and not gate.silence and not self.out.queue.empty():
                    # One bounded pause per candidate, even under continuous noise.
                    self.out.hold = gate.token
                    self.out.hold_until = time.monotonic() + 2
                if clip:
                    self.clips.append(clip)
                    if not self.recognizer or self.recognizer.done():
                        self.recognizer = asyncio.create_task(self.recognize())

    async def recognize(self):
        # A tentative interruption must never cancel a real response. Keep
        # recognition serial and separate from gateway dispatch and synthesis.
        while self.clips and not self.closed:
            marker, pcm = self.clips.popleft()
            try:
                text = await asyncio.to_thread(transcribe, self.service.media, pcm)
            except Exception as exc:
                log.warning("Voice recognition failed (%s)", type(exc).__name__)
                continue
            finally:
                if self.out.hold is marker:
                    self.out.hold = None
            if not text or self.closed or not self.allowed():
                continue
            self.interrupt()
            if self.worker and not self.worker.done():
                self.worker.cancel()
            self.turn = Turn(self)
            self.worker = asyncio.create_task(self.process(self.turn, text))

    async def process(self, turn, text):
        try:
            if not turn.active() or not self.allowed():
                return
            self.record("You", text)
            token = current.set(turn)
            try:
                await self.service.dispatch(self.peer, text)
            finally:
                current.reset(token)
        except Exception as exc:
            # A failed admission or reply affects just this request. Keep the
            # established audio path available for the next utterance.
            log.warning("Voice turn failed (%s), keeping call open", type(exc).__name__)


class RegistrationError(Exception):
    """Only local, non-sensitive registration diagnostics belong here."""


class VoiceService:
    def __init__(self, endpoint, keys, media, allowed, dispatch, deliver=None, *, on_registration_change=None,
                 ollama_model="", ollama_voice="", tts="", phonon_voice="", speed=None):
        if len(endpoint) > 96 or not re.fullmatch(r"wss://[a-z0-9.-]+(?::[0-9]{1,5})?/v1", endpoint):
            raise ValueError("invalid voice endpoint")
        self.endpoint, self.keys, self.media = endpoint, keys, media
        self.allowed, self.dispatch, self.deliver = allowed, dispatch, deliver
        self.public = keys.public_key().to_hex()
        self.registered = False
        self.on_registration_change = on_registration_change
        self.ollama_model = ollama_model or ""
        self.ollama_voice = ollama_voice or ""
        self.speed = playback_speed(speed)
        self.phonon = PhononSpeech(phonon_voice) if (tts or "").strip().lower() == "phonon" else None

    def _registration(self, active):
        if self.registered != active:
            self.registered = active
            if self.on_registration_change:
                self.on_registration_change()

    async def run(self):
        delay = 2
        while True:
            started = time.monotonic()
            try:
                async with connect(self.endpoint, max_size=65536, compression=None, proxy=None) as socket:
                    await self.session(socket)
            except Exception as exc:
                # A completed WebSocket upgrade doesn't imply successful NIP-42.
                # Never log arbitrary frames, URLs, SDP, or TURN credentials.
                if time.monotonic() - started >= 60:
                    delay = 2
                reason = str(exc) if isinstance(exc, RegistrationError) else type(exc).__name__
                if getattr(getattr(exc, "rcvd", None), "code", None) == 1008:
                    reason = "relay policy rejection (1008), check endpoint and clock"
                log.warning("Voice %s disconnected (%s), retrying in %ds", self.public[:12], reason, delay)
            await asyncio.sleep(delay)
            delay = min(60, delay * 2)

    async def session(self, socket):
        try:
            await self._session(socket)
        finally:
            self._registration(False)

    async def _session(self, socket):
        hello = json.loads(await asyncio.wait_for(socket.recv(), 10))
        if hello["type"] != "challenge" or not HEX.fullmatch(hello["challenge"]):
            raise ValueError("missing challenge")

        async def send(op, **kwargs):
            payload = dict(op=op, endpoint=self.endpoint, challenge=hello["challenge"], **kwargs)
            event = signed(self.keys, payload)
            await socket.send(event)
            return json.loads(event)["id"]

        await send("register")
        request = json.loads(await asyncio.wait_for(socket.recv(), 10))
        if isinstance(request, list) and len(request) == 2 and request[0] == "AUTH":
            if not isinstance(request[1], str) or not HEX.fullmatch(request[1]):
                raise ValueError("invalid AUTH challenge")
            builder = ns.EventBuilder(ns.Kind(22242), "").tags([
                ns.Tag.parse(["relay", self.endpoint]), ns.Tag.parse(["challenge", request[1]])])
            auth = json.loads(sign_builder(self.keys, builder))
            await socket.send(json.dumps(["AUTH", auth]))
            ack = json.loads(await asyncio.wait_for(socket.recv(), 10))
            if not isinstance(ack, list) or len(ack) != 4 or ack[:2] != ["OK", auth["id"]] or ack[2] is not True:
                raise RegistrationError("NIP-42 rejected, check allowed bot key, duplicate connections and clock")
            request = json.loads(await asyncio.wait_for(socket.recv(), 10))
        # Version 0.6.0 responds directly to the signed registration.
        if request != {"type": "registered"}:
            raise RegistrationError("expected registration confirmation")
        self._registration(True)
        log.info("Voice %s registered", self.public[:12])
        call = None
        try:
            while True:
                if call and (reason := call.end_reason()):
                    try:
                        await send("end", to=call.peer, id=call.id)
                    finally:
                        await call.close(reason)
                    call = None
                try:
                    frame = json.loads(await asyncio.wait_for(socket.recv(), 1))
                except asyncio.TimeoutError:
                    continue
                if frame["type"] == "registered":
                    continue
                if frame["type"] in ("ended", "ice"):
                    if call and call.id == frame["id"]:
                        if frame["type"] == "ended":
                            await call.close("peer or relay ended call")
                            call = None
                        else:
                            call.ice = frame["ice"]
                    continue
                peer, msg = verified(frame["event"], self.endpoint, self.public)
                if msg["op"] == "call" and not call:
                    if not self.allowed(peer):
                        await send("end", to=peer, id=msg["id"])
                        continue
                    call = Call(self, peer, msg["id"], msg.get("transcript") == "yes")
                    call.warmup = asyncio.create_task(call.warm())
                    call.accept = await send("accept", to=peer, id=call.id)
                elif (msg["op"] == "offer" and call and peer == call.peer and
                      msg["id"] == call.id and msg["accept"] == call.accept):
                    answer = await asyncio.wait_for(call.answer(msg["sdp"]), 20)
                    await send("answer", to=peer, id=call.id, accept=call.accept, sdp=answer)
                else:
                    raise ValueError("unexpected voice signal")
        finally:
            if call:
                await call.close()
