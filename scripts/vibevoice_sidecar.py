#!/usr/bin/env python3
"""
Supervised local VibeVoice-Realtime-0.5B streaming HTTP sidecar for Voice Assistant (macOS).
Runs on 127.0.0.1:<port> using Apple Silicon MPS (or CPU fallback) and streams 24,000 Hz
signed 16-bit mono PCM chunks with sub-300 ms first-audio latency.
"""
import argparse
import copy
import json
import os
import sys
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Dict, Iterator, Optional

import numpy as np
import torch

from vibevoice.modular.modeling_vibevoice_streaming_inference import (
    VibeVoiceStreamingForConditionalGenerationInference,
)
from vibevoice.modular.streamer import AudioStreamer
from vibevoice.processor.vibevoice_streaming_processor import (
    VibeVoiceStreamingProcessor,
)

SAMPLE_RATE = 24_000


class VibeVoiceEngine:
    def __init__(self, model_id: str, voices_dir: Optional[str], steps: int = 5) -> None:
        self.model_id = model_id
        self.steps = steps
        self.device = "mps" if torch.backends.mps.is_available() else "cpu"
        self.torch_device = torch.device(self.device)
        self.processor: Optional[VibeVoiceStreamingProcessor] = None
        self.model: Optional[VibeVoiceStreamingForConditionalGenerationInference] = None
        self.voice_paths: Dict[str, Path] = {}
        self.voice_cache: Dict[str, object] = {}
        self.default_voice: str = "en-Carter_man"
        self.voices_dir_override = voices_dir
        self.voices_root: Optional[Path] = None
        self.lock = threading.Lock()

    def load(self) -> None:
        self.processor = VibeVoiceStreamingProcessor.from_pretrained(self.model_id)
        self.model = VibeVoiceStreamingForConditionalGenerationInference.from_pretrained(
            self.model_id,
            torch_dtype=torch.float32,
            device_map=None if self.device == "mps" else "cpu",
            attn_implementation="sdpa",
        )
        if self.device == "mps":
            self.model.to("mps")
        self.model.eval()
        self.model.model.noise_scheduler = self.model.model.noise_scheduler.from_config(
            self.model.model.noise_scheduler.config,
            algorithm_type="sde-dpmsolver++",
            beta_schedule="squaredcos_cap_v2",
        )
        self.model.set_ddpm_inference_steps(num_steps=self.steps)

        voices_dir = self._discover_voices_dir().resolve()
        self.voices_root = voices_dir
        for pt_file in sorted(voices_dir.rglob("*.pt")):
            self.voice_paths[pt_file.stem] = pt_file.resolve()
        if not self.voice_paths:
            raise RuntimeError(f"No .pt voice presets found in {voices_dir}")
        if self.default_voice not in self.voice_paths:
            self.default_voice = next(iter(self.voice_paths))
        self._load_voice(self.default_voice)

    def _discover_voices_dir(self) -> Path:
        candidates = []
        if self.voices_dir_override:
            candidates.append(Path(self.voices_dir_override))
        import vibevoice
        pkg_root = Path(vibevoice.__file__).resolve().parent.parent
        candidates.append(pkg_root / "demo" / "voices" / "streaming_model")
        for candidate in candidates:
            if candidate.is_dir():
                return candidate
        raise RuntimeError("Could not locate VibeVoice streaming_model voice presets directory")

    def _load_voice(self, key: str) -> object:
        chosen = key if key in self.voice_paths else self.default_voice
        if chosen not in self.voice_cache:
            voice_path = self.voice_paths[chosen].resolve()
            if self.voices_root is not None and not voice_path.is_relative_to(self.voices_root):
                raise RuntimeError(f"Refusing to load voice preset outside {self.voices_root}: {voice_path}")
            # Upstream VibeVoice streaming .pt presets serialize transformers ModelOutput (OrderedDict subclass),
            # which PyTorch 2.6+ WeightsUnpickler rejects on SETITEMS even with safe_globals.
            self.voice_cache[chosen] = torch.load(
                voice_path,
                map_location=self.torch_device,
                weights_only=False,
            )
        return self.voice_cache[chosen]

    def stream_pcm16(
        self,
        text: str,
        voice: Optional[str],
        cfg_scale: float,
        steps: int,
        stop_event: threading.Event,
    ) -> Iterator[bytes]:
        cleaned = text.replace("\u2019", "'").strip()
        if not cleaned:
            return

        with self.lock:
            assert self.processor is not None and self.model is not None
            prefilled = self._load_voice(voice or self.default_voice)
            if steps > 0 and steps != self.steps:
                self.model.set_ddpm_inference_steps(num_steps=steps)
                self.steps = steps

            processed = self.processor.process_input_with_cached_prompt(
                text=cleaned,
                cached_prompt=prefilled,
                padding=True,
                return_tensors="pt",
                return_attention_mask=True,
            )
            inputs = {
                k: v.to(self.torch_device) if hasattr(v, "to") else v
                for k, v in processed.items()
            }
            streamer = AudioStreamer(batch_size=1, stop_signal=None, timeout=None)
            errors = []

            def run() -> None:
                try:
                    self.model.generate(
                        **inputs,
                        max_new_tokens=None,
                        cfg_scale=cfg_scale,
                        tokenizer=self.processor.tokenizer,
                        generation_config={"do_sample": False, "temperature": 1.0, "top_p": 1.0},
                        audio_streamer=streamer,
                        stop_check_fn=stop_event.is_set,
                        verbose=False,
                        refresh_negative=True,
                        all_prefilled_outputs=copy.deepcopy(prefilled),
                    )
                except Exception as exc:
                    errors.append(exc)
                    traceback.print_exc()
                    streamer.end()

            worker = threading.Thread(target=run, daemon=True)
            worker.start()
            try:
                for chunk in streamer.get_stream(0):
                    if stop_event.is_set():
                        break
                    if torch.is_tensor(chunk):
                        arr = chunk.detach().cpu().to(torch.float32).numpy()
                    else:
                        arr = np.asarray(chunk, dtype=np.float32)
                    arr = arr.reshape(-1)
                    peak = float(np.max(np.abs(arr))) if arr.size else 0.0
                    if peak > 1.0:
                        arr = arr / peak
                    pcm = (np.clip(arr, -1.0, 1.0) * 32767.0).astype(np.int16)
                    yield pcm.tobytes()
            finally:
                was_aborted = stop_event.is_set()
                stop_event.set()
                streamer.end()
                # Always wait for MPS kernel execution to finish before releasing self.lock
                worker.join(timeout=30.0)
                if errors and not was_aborted:
                    raise errors[0]


def make_handler(engine: VibeVoiceEngine, auth_key: str):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return

        def _authorized(self) -> bool:
            if not auth_key:
                return True
            header = self.headers.get("Authorization", "")
            return header == f"Bearer {auth_key}"

        def do_GET(self) -> None:
            if not self._authorized():
                self.send_error(401)
                return
            if self.path == "/health":
                body = json.dumps({
                    "status": "ok",
                    "device": engine.device,
                    "sample_rate": SAMPLE_RATE,
                    "default_voice": engine.default_voice,
                    "voices": list(engine.voice_paths.keys()),
                }).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_error(404)

        def do_POST(self) -> None:
            if not self._authorized():
                self.send_error(401)
                return
            if self.path != "/speak":
                self.send_error(404)
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if length < 0 or length > 65_536:
                    self.send_error(413, "Payload too large")
                    return
                raw = self.rfile.read(length) if length > 0 else b"{}"
                payload = json.loads(raw.decode("utf-8"))
                text = str(payload.get("text", "")).strip()
                voice = payload.get("voice")
                cfg = float(payload.get("cfg_scale", 1.5))
                steps = int(payload.get("steps", 5))
            except (ValueError, json.JSONDecodeError):
                self.send_error(400, "Invalid JSON request")
                return

            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("X-Sample-Rate", str(SAMPLE_RATE))
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()

            stop_event = threading.Event()
            try:
                for pcm_bytes in engine.stream_pcm16(text, voice, cfg, steps, stop_event):
                    if not pcm_bytes:
                        continue
                    header = f"{len(pcm_bytes):X}\r\n".encode("ascii")
                    self.wfile.write(header)
                    self.wfile.write(pcm_bytes)
                    self.wfile.write(b"\r\n")
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                stop_event.set()
                self.close_connection = True
            except Exception:
                stop_event.set()
                self.close_connection = True
                traceback.print_exc()

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--model", default="microsoft/VibeVoice-Realtime-0.5B")
    parser.add_argument("--voices-dir", default=None)
    parser.add_argument("--steps", type=int, default=5)
    parser.add_argument("--api-key", default="")
    args = parser.parse_args()

    engine = VibeVoiceEngine(model_id=args.model, voices_dir=args.voices_dir, steps=args.steps)
    engine.load()
    server = ThreadingHTTPServer((args.host, args.port), make_handler(engine, args.api_key))
    sys.stdout.write(f"READY port={args.port} device={engine.device}\n")
    sys.stdout.flush()
    server.serve_forever()


if __name__ == "__main__":
    main()
