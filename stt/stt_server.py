"""Keep Whisper warm while in use: POST a wav path to :5057 (X-Lang: en | tr), get the transcript back.
Saves the ~3 s model load that `uvx mlx_whisper` pays on every call.
GET /model?lang=tr says whether that language's model is on disk, and downloads it if not.

The model sits in Metal/unified memory (invisible in ps RSS), so it is dropped after
STT_IDLE_S seconds without a request and reloaded on the next one (~3 s once, then warm again).
Run: uv run --with mlx-whisper --with numpy python stt_server.py"""
import gc, json, os, threading, time, wave
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from http.server import BaseHTTPRequestHandler, HTTPServer
import mlx.core as mx
import mlx.nn as nn
import mlx_whisper
import mlx_whisper.whisper as _w
import numpy as np
from huggingface_hub import snapshot_download
from mlx_whisper.transcribe import ModelHolder

# English: a small English-only model (~0.5 GB). Turkish needs a multilingual one, and small is poor at it: turbo (~1.6 GB).
MODEL_EN = os.environ.get("STT_MODEL", "mlx-community/whisper-small.en-mlx")
MODEL_TR = os.environ.get("STT_MODEL", "mlx-community/whisper-large-v3-turbo")
def model_for(lang):
    return MODEL_EN if lang == "en" else MODEL_TR

# Downloads run in their own thread, outside `lock`: fetching 1.6 GB must not stall a live meeting.
downloads = {}                   # model -> "downloading" | "failed: <why>"
dl_lock = threading.Lock()
def on_disk(model):
    try:
        d = Path(model) if Path(model).exists() else Path(snapshot_download(model, local_files_only=True))
    except Exception:
        return False
    return (d / "config.json").exists() and any((d / w).exists() for w in ("weights.safetensors", "weights.npz"))
def model_state(model):
    """"ready" | "downloading" | "failed: <why>" (told once, the next call tries again). Starts the download if needed."""
    with dl_lock:
        s = downloads.get(model)
        if s == "downloading":
            return s
        if s:
            return downloads.pop(model)
        if on_disk(model):
            return "ready"
        downloads[model] = "downloading"
    def fetch():
        try:
            log(f"downloading {model}")
            snapshot_download(model)
            with dl_lock: downloads.pop(model, None)
            log(f"downloaded {model}")
        except Exception as e:
            with dl_lock: downloads[model] = f"failed: {e}"
            log(f"download failed: {model}: {e}")
    threading.Thread(target=fetch, daemon=True).start()
    return "downloading"
IDLE_S = int(os.environ.get("STT_IDLE_S", "120"))
lock = threading.Lock()          # one transcription at a time; also guards unload vs. use
last_use = time.time()

# X-Context: Whisper always encodes a padded 30 s window; for a short live chunk most of that is silence and
# most of the time. ctx_frames (set per request, under `lock`) makes the encoder see only the first N seconds
# (mel cut to 2*frames, positional embedding to frames). None = stock encoder, untouched.
ctx_frames = None
_stock_encode = _w.AudioEncoder.__call__
def _encode(self, x):
    if ctx_frames is None or x.shape[1] <= 2 * ctx_frames:
        return _stock_encode(self, x)
    x = nn.gelu(self.conv1(x[:, :2 * ctx_frames]))
    x = nn.gelu(self.conv2(x))
    x = x + self._positional_embedding[:x.shape[1]]
    for block in self.blocks:
        x, _, _ = block(x)
    return self.ln_post(x)
_w.AudioEncoder.__call__ = _encode

def read_wav(path):
    """16 kHz mono 16-bit WAV -> float32 without spawning ffmpeg (~40 ms per call). Anything else: None (old path)."""
    if not path.lower().endswith(".wav"):
        return None
    try:
        with wave.open(path, "rb") as f:
            if (f.getframerate(), f.getnchannels(), f.getsampwidth()) != (16000, 1, 2):
                return None
            if f.getnframes() == 0:
                return None                     # header without a length: let ffmpeg read it
            raw = f.readframes(f.getnframes())
            return np.frombuffer(raw[: len(raw) // 2 * 2], np.int16).astype(np.float32) / 32768.0
    except (wave.Error, EOFError, OSError, ValueError):
        return None

def tr_or_en(audio):
    """"auto" for a TR/EN-only user: Whisper's own language id, restricted to Turkish or English
    (plain auto guessed Portuguese/Korean on short room chunks). Full 30 s window."""
    from mlx_whisper.audio import log_mel_spectrogram, pad_or_trim, N_FRAMES, N_SAMPLES
    from mlx_whisper.decoding import detect_language
    model = ModelHolder.get_model(MODEL_TR, mx.float16)
    mel = log_mel_spectrogram(audio, n_mels=model.dims.n_mels, padding=N_SAMPLES)
    mel = pad_or_trim(mel[:N_FRAMES], N_FRAMES, axis=-2).astype(mx.float16)
    _, probs = detect_language(model, mel)
    p = probs[0] if isinstance(probs, list) else probs
    return "tr" if p.get("tr", 0) >= p.get("en", 0) else "en"

def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        if u.path != "/model":
            self.send_response(200); self.end_headers(); self.wfile.write(b"ok"); return
        out = model_state(model_for(parse_qs(u.query).get("lang", ["en"])[0])).encode()
        self.send_response(200); self.end_headers(); self.wfile.write(out)

    def do_POST(self):
        global last_use, ctx_frames
        path = self.rfile.read(int(self.headers["Content-Length"])).decode()
        model = model_for(self.headers.get("X-Lang", "en"))
        if (state := model_state(model)) != "ready":     # never download inside a transcription request
            self.send_response(503); self.end_headers(); self.wfile.write(state.encode()); return
        with lock:
            cold = ModelHolder.model is None or ModelHolder.model_path != model
            t0 = time.time()
            lang = self.headers.get("X-Lang", "en")
            # Optional Whisper initial_prompt (glossary: names, ticket prefixes, service names), base64 UTF-8
            # because HTTP headers are latin-1. Absent = old behaviour.
            import base64
            hint = self.headers.get("X-Prompt-B64")
            hint = base64.b64decode(hint).decode("utf-8", "replace")[:800] if hint else None  # "auto": Whisper detects it (the tablet's meeting listener, Turkish or English)
            audio = read_wav(path)
            # Optional, absent = unchanged behaviour (other clients may use this server):
            # X-Context: <seconds> shortens the encoder window (see _encode) when the audio is known to fit;
            # X-Temp: 0 skips the temperature fallback (wrong-language chunks: ~13 s -> ~2 s).
            extra = {}
            try:
                ctx_s = float(self.headers.get("X-Context") or 0)
            except ValueError:
                ctx_s = 0
            if lang == "auto" and audio is not None and len(audio) > 0:
                try:
                    lang = tr_or_en(audio)
                except Exception as e:          # never fail a request over the id: plain auto then
                    log(f"tr/en ayrımı olmadı: {e}")
            # Live sends both: the fallback loops were most of the 8–16 s; a loop
            # that slips through is collapsed by the client and redone by the final pass.
            if 0 < ctx_s < 30 and audio is not None and len(audio) <= ctx_s * 16000:
                ctx_frames = int(ctx_s * 50)
            if self.headers.get("X-Temp") == "0":
                extra["temperature"] = 0.0
            words = self.headers.get("X-Words") == "1"    # who-said-what: each word's time (meetingd final pass)
            if words:
                extra["word_timestamps"] = True
            try:
                r = mlx_whisper.transcribe(path if audio is None else audio, path_or_hf_repo=model,
                                           language=None if lang == "auto" else lang,
                                           condition_on_previous_text=False, initial_prompt=hint, **extra)  # curbs repeat loops
            finally:
                ctx_frames = None
            last_use = time.time()
            if cold:
                log(f"model reloaded ({last_use - t0:.1f} s incl. transcription)")
        if words:
            out = json.dumps({"text": "\n".join(s["text"].strip() for s in r["segments"]),
                              "words": [[w["word"], round(w["start"], 2), round(w["end"], 2)]
                                        for s in r["segments"] for w in s.get("words", [])]}, ensure_ascii=False).encode()
        else:
            out = "\n".join(s["text"].strip() for s in r["segments"]).encode()
        self.send_response(200); self.end_headers(); self.wfile.write(out)
    def log_message(self, *a): pass

def unloader():
    while True:
        time.sleep(30)
        with lock:
            if ModelHolder.model is not None and time.time() - last_use > IDLE_S:
                ModelHolder.model = ModelHolder.model_path = None
                gc.collect()
                mx.clear_cache()
                log(f"idle {IDLE_S}s: model unloaded")

mlx_whisper.transcribe(np.zeros(16000, np.float32), path_or_hf_repo=MODEL_EN)  # warm up (loads the model)
threading.Thread(target=unloader, daemon=True).start()
print("stt ready", flush=True)
HTTPServer(("127.0.0.1", int(os.environ.get("STT_PORT", "5057"))), H).serve_forever()
