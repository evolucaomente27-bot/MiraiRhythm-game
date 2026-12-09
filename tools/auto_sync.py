#!/usr/bin/env python3
"""
MiraiRhythm Auto-Sync:
Downloads audio from YouTube (via yt-dlp) or reads a local audio file (.mp3/.wav/.ogg/etc.),
detects BPM and rhythmic hit timestamps, and exports a MiraiRhythm .json + audio file.
Zero external pip dependencies (uses Python stdlib + yt-dlp + ffmpeg on PATH).
"""

import argparse
import array
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import wave

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")


DENSITY_CONFIG = {
    "easy": {"min_gap": 0.55, "thresh_mult": 1.65, "fast_gap": 0.0},
    "normal": {"min_gap": 0.34, "thresh_mult": 1.38, "fast_gap": 0.28},
    "hard": {"min_gap": 0.20, "thresh_mult": 1.18, "fast_gap": 0.30},
}


def make_safe_id(text: str) -> str:
    cleaned = re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")
    if not cleaned:
        cleaned = "musica"
    cleaned = cleaned[:40]
    return f"{cleaned}_{int(time.time())}"


def run_cmd(cmd: list[str]) -> tuple[int, str, str]:
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    return proc.returncode, proc.stdout, proc.stderr


def is_url(source: str) -> bool:
    return source.startswith("http://") or source.startswith("https://")


def download_youtube(url: str, temp_dir: str) -> tuple[str, str, str]:
    code, out, err = run_cmd(["yt-dlp", "--no-playlist", "-j", url])
    title = "Música YouTube"
    artist = "YouTube"
    if code == 0 and out.strip():
        try:
            meta = json.loads(out.splitlines()[0])
            title = meta.get("title") or title
            artist = meta.get("artist") or meta.get("uploader") or artist
        except json.JSONDecodeError:
            pass

    out_tmpl = os.path.join(temp_dir, "yt_audio.%(ext)s")
    code, out, err = run_cmd([
        "yt-dlp",
        "--no-playlist",
        "-x",
        "--audio-format", "mp3",
        "--audio-quality", "192K",
        "-o", out_tmpl,
        url,
    ])
    if code != 0:
        raise RuntimeError(f"Falha ao baixar do YouTube via yt-dlp: {err.strip() or out.strip()}")

    mp3_path = os.path.join(temp_dir, "yt_audio.mp3")
    if not os.path.exists(mp3_path):
        for fname in os.listdir(temp_dir):
            if fname.startswith("yt_audio."):
                mp3_path = os.path.join(temp_dir, fname)
                break
    if not os.path.exists(mp3_path):
        raise RuntimeError("Arquivo de áudio baixado não foi encontrado.")

    return mp3_path, title, artist


def decode_to_mono_wav(audio_path: str, wav_path: str) -> None:
    code, out, err = run_cmd([
        "ffmpeg",
        "-y",
        "-i", audio_path,
        "-ac", "1",
        "-ar", "22050",
        "-sample_fmt", "s16",
        wav_path,
    ])
    if code != 0 or not os.path.exists(wav_path):
        raise RuntimeError(f"Falha ao decodificar áudio com ffmpeg: {err.strip()}")


def analyze_beats(wav_path: str, density: str) -> tuple[float, list[dict]]:
    cfg = DENSITY_CONFIG.get(density, DENSITY_CONFIG["normal"])

    with wave.open(wav_path, "rb") as wf:
        sr = wf.getframerate()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)

    samples = array.array("h")
    samples.frombytes(raw)
    if sys.byteorder == "big":
        samples.byteswap()

    total_samples = len(samples)
    if total_samples < sr:
        raise RuntimeError("Áudio muito curto para detectar batidas.")

    # Low-pass filtered copy to emphasize kick/bass transients + full-band energy
    win = 512
    hop = 256
    fps = sr / float(hop)

    energies: list[float] = []
    lp_prev = 0.0
    alpha = 0.18

    for start in range(0, total_samples - win, hop):
        e_full = 0.0
        e_bass = 0.0
        for i in range(start, start + win):
            v = samples[i] / 32768.0
            lp_prev = lp_prev + alpha * (v - lp_prev)
            e_full += v * v
            e_bass += lp_prev * lp_prev
        rms_full = math.sqrt(e_full / win)
        rms_bass = math.sqrt(e_bass / win)
        energies.append(rms_full * 0.45 + rms_bass * 0.85)

    n_env = len(energies)
    flux = [0.0] * n_env
    for i in range(1, n_env):
        diff = energies[i] - energies[i - 1]
        flux[i] = diff if diff > 0.0 else 0.0

    # Estimate BPM via autocorrelation in 70..180 BPM range
    min_lag = int(round(fps * 60.0 / 180.0))
    max_lag = int(round(fps * 60.0 / 70.0))
    best_lag = int(round(fps * 60.0 / 120.0))
    best_corr = -1.0
    sample_limit = min(n_env, int(fps * 45.0))
    for lag in range(min_lag, min(max_lag + 1, sample_limit // 2)):
        corr = 0.0
        for i in range(sample_limit - lag):
            corr += flux[i] * flux[i + lag]
        if corr > best_corr:
            best_corr = corr
            best_lag = lag

    bpm = round(60.0 * fps / float(best_lag), 1)
    bpm = max(60.0, min(190.0, bpm))

    # Adaptive local threshold peak-picking
    half_w = int(round(fps * 0.22))
    mean_flux = sum(flux) / max(1, n_env)
    noise_floor = mean_flux * 0.85

    min_gap = cfg["min_gap"]
    thresh_mult = cfg["thresh_mult"]
    fast_gap = cfg["fast_gap"]

    notes: list[dict] = []
    last_time = -10.0

    for i in range(2, n_env - 2):
        val = flux[i]
        if val <= noise_floor:
            continue
        if not (val >= flux[i - 1] and val >= flux[i + 1]):
            continue

        lo = max(0, i - half_w)
        hi = min(n_env, i + half_w + 1)
        local_avg = sum(flux[lo:hi]) / float(hi - lo)
        if val < local_avg * thresh_mult:
            continue

        t = round(i / fps, 3)
        if t < 0.8:
            continue
        gap = t - last_time
        if gap < min_gap:
            continue

        note_type = "fast" if (fast_gap > 0.0 and gap < fast_gap) else "normal"
        notes.append({"time": t, "type": note_type})
        last_time = t

    if not notes:
        # Fallback to steady BPM grid if track has very flat dynamics
        duration = total_samples / float(sr)
        step = 60.0 / bpm
        t = 1.0
        while t < duration - 0.5:
            notes.append({"time": round(t, 3), "type": "normal"})
            t += step

    return bpm, notes


def main() -> None:
    parser = argparse.ArgumentParser(description="MiraiRhythm Auto-Sync")
    parser.add_argument("--source", required=True, help="YouTube URL or local audio file")
    parser.add_argument("--out-dir", required=True, help="Output directory for JSON and audio")
    parser.add_argument("--density", default="normal", choices=["easy", "normal", "hard"])
    parser.add_argument("--audio-prefix", default="user://songs/", help="Prefix stored in audio_path")
    parser.add_argument("--title", default="", help="Optional title override")
    parser.add_argument("--artist", default="", help="Optional artist override")
    args = parser.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)

    with tempfile.TemporaryDirectory() as tmp:
        if is_url(args.source):
            src_audio, title, artist = download_youtube(args.source, tmp)
        else:
            if not os.path.exists(args.source):
                raise RuntimeError(f"Arquivo não encontrado: {args.source}")
            src_audio = args.source
            title = os.path.splitext(os.path.basename(src_audio))[0]
            artist = "Local MP3"

        if args.title.strip():
            title = args.title.strip()
        if args.artist.strip():
            artist = args.artist.strip()

        safe_id = make_safe_id(title)
        ext = os.path.splitext(src_audio)[1].lower().lstrip(".")
        if ext not in ("mp3", "ogg", "wav"):
            # Convert unsupported formats (m4a, webm, flac) to mp3
            dest_audio_name = f"{safe_id}.mp3"
            dest_audio_path = os.path.join(args.out_dir, dest_audio_name)
            code, _, err = run_cmd(["ffmpeg", "-y", "-i", src_audio, "-q:a", "2", dest_audio_path])
            if code != 0:
                raise RuntimeError(f"Erro ao converter áudio para MP3: {err.strip()}")
        else:
            dest_audio_name = f"{safe_id}.{ext}"
            dest_audio_path = os.path.join(args.out_dir, dest_audio_name)
            shutil.copy2(src_audio, dest_audio_path)

        wav_path = os.path.join(tmp, "analyze.wav")
        decode_to_mono_wav(dest_audio_path, wav_path)
        bpm, notes = analyze_beats(wav_path, args.density)

        prefix = args.audio_prefix.rstrip("/") + "/"
        song_json = {
            "title": title,
            "artist": artist,
            "bpm": bpm,
            "offset": 0.0,
            "audio_path": prefix + dest_audio_name,
            "notes": notes,
        }

        dest_json_path = os.path.join(args.out_dir, f"{safe_id}.json")
        with open(dest_json_path, "w", encoding="utf-8") as f:
            json.dump(song_json, f, indent=2, ensure_ascii=False)

        print(json.dumps({
            "ok": True,
            "json_path": dest_json_path,
            "title": title,
            "artist": artist,
            "bpm": bpm,
            "note_count": len(notes),
        }, ensure_ascii=True))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=True))
        sys.exit(1)
