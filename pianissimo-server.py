#!/usr/bin/env python3
"""Local HTTP transcription server for Swedish using KlangAI/pianissimo-sv-mlx.

Listens on 127.0.0.1:8179. Keeps the MLX model warm in Apple Silicon GPU memory
(~1.3 GB RSS) for ~0.25s Swedish dictation with built-in vocabulary phrase
boosting (reloaded automatically when vocabulary.txt changes).
"""
import argparse
import io
import os
import subprocess
import sys
import threading
import time
import wave
from email import message_from_bytes
from email.policy import default as email_policy
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs

import mlx.core as mx
import numpy as np
from huggingface_hub import snapshot_download

SAMPLE_RATE = 16000
MIN_SAMPLES = int(0.1 * SAMPLE_RATE)
SILENCE_PEAK = 1e-4


def read_wav_bytes(data: bytes) -> np.ndarray:
    """Decode 16 kHz mono 16-bit PCM WAV directly; fall back to sox if needed."""
    try:
        with wave.open(io.BytesIO(data), "rb") as w:
            if w.getnchannels() == 1 and w.getsampwidth() == 2 and w.getframerate() == SAMPLE_RATE:
                frames = w.readframes(w.getnframes())
                return np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768.0
    except wave.Error:
        pass
    out = subprocess.run(
        ["/opt/homebrew/bin/sox", "-", "-t", "raw", "-e", "signed-integer", "-b", "16", "-c", "1", "-r", str(SAMPLE_RATE), "-"],
        input=data,
        capture_output=True,
        check=True,
    ).stdout
    return np.frombuffer(out, dtype=np.int16).astype(np.float32) / 32768.0


def load_vocab(path: Path) -> list[str]:
    if not path.is_file():
        return []
    words = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            words.append(line)
    return words


class Engine:
    def __init__(self, repo_id: str, vocab_path: Path):
        self.vocab_path = vocab_path
        self._lock = threading.Lock()
        self._vocab_mtime = -1.0
        self._boost_tree = None
        self._vocab_count = 0

        t0 = time.time()
        try:
            model_dir = snapshot_download(repo_id, local_files_only=True)
        except Exception:
            model_dir = snapshot_download(repo_id)

        sys.path.insert(0, model_dir)
        import pianissimo_mlx  # type: ignore
        from phrase_boost import PhraseBoost  # type: ignore

        self._pm = pianissimo_mlx
        self._PhraseBoost = PhraseBoost
        self.model = pianissimo_mlx.load(model_dir)
        self._refresh_vocab()

        # Warm up Metal kernels once so the very first real dictation is fast.
        warmup = np.zeros(int(0.5 * SAMPLE_RATE), dtype=np.float32)
        self._pm.transcribe(self.model, warmup, boost=None)
        mx.clear_cache()
        print(
            f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] pianissimo-server ready "
            f"model={repo_id} vocab={self._vocab_count} load={time.time()-t0:.2f}s",
            flush=True,
        )

    def _refresh_vocab(self):
        try:
            mtime = self.vocab_path.stat().st_mtime
        except OSError:
            mtime = -1.0
        if mtime == self._vocab_mtime:
            return
        self._vocab_mtime = mtime
        words = load_vocab(self.vocab_path)
        self._vocab_count = len(words)
        if words:
            self._boost_tree = self._PhraseBoost(
                words,
                self.model.tokenizer_path,
                vocab_size=len(self.model.vocabulary),
            )
        else:
            self._boost_tree = None

    def transcribe(self, audio: np.ndarray) -> tuple[str, float, float, float]:
        dur = len(audio) / SAMPLE_RATE
        peak = float(np.max(np.abs(audio))) if len(audio) else 0.0
        if len(audio) < MIN_SAMPLES or peak < SILENCE_PEAK:
            return "", dur, peak, 0.0

        t0 = time.time()
        with self._lock:
            self._refresh_vocab()
            tree = self._boost_tree
            if len(audio) <= 120 * SAMPLE_RATE:
                res = self._pm._transcribe_piece(self.model, audio, tree, 1.0)
                text = res.text.strip()
            else:
                res = self._pm.transcribe(
                    self.model,
                    audio,
                    boost=load_vocab(self.vocab_path) or None,
                )
                text = res.text.strip()
            mx.clear_cache()
        return text, dur, peak, (time.time() - t0) * 1000.0


def make_handler(engine: Engine):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            return

        def _send(self, code: int, body: str, ctype: str = "text/plain; charset=utf-8"):
            raw = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            if self.path in ("/", "/health"):
                self._send(200, "ok\n")
            else:
                self._send(404, "not found\n")

        def do_POST(self):
            if self.path.split("?", 1)[0] != "/inference":
                self._send(404, "not found\n")
                return
            try:
                ctype = self.headers.get("Content-Type", "")
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length > 0 else b""

                wav_bytes = None
                if "multipart/form-data" in ctype:
                    raw_msg = f"Content-Type: {ctype}\r\nMIME-Version: 1.0\r\n\r\n".encode("utf-8") + body
                    msg = message_from_bytes(raw_msg, policy=email_policy)
                    for part in msg.iter_parts():
                        name = part.get_param("name", header="content-disposition")
                        if name == "file":
                            wav_bytes = part.get_payload(decode=True)
                            break
                        if name == "path":
                            p = part.get_content().strip()
                            wav_bytes = Path(p).read_bytes()
                            break
                elif "application/x-www-form-urlencoded" in ctype:
                    qs = parse_qs(body.decode("utf-8", errors="replace"))
                    if "path" in qs:
                        wav_bytes = Path(qs["path"][0]).read_bytes()
                else:
                    wav_bytes = body

                if not wav_bytes:
                    self._send(400, "missing audio\n")
                    return

                audio = read_wav_bytes(wav_bytes)
                text, dur, peak, ms = engine.transcribe(audio)
                print(
                    f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] dur={dur:.2f}s peak={peak:.3f} "
                    f"infer={ms:.0f}ms chars={len(text)}",
                    flush=True,
                )
                self._send(200, text)
            except Exception as e:
                print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] ERROR: {e}", flush=True)
                self._send(500, f"error: {e}\n")

    return Handler


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8179)
    p.add_argument("--model", default="KlangAI/pianissimo-sv-mlx")
    p.add_argument("--vocab", default=str(Path(__file__).resolve().parent / "vocabulary.txt"))
    args = p.parse_args()

    engine = Engine(args.model, Path(args.vocab))
    server = HTTPServer((args.host, args.port), make_handler(engine))
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] listening on http://{args.host}:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
