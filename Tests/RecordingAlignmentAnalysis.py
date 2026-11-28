"""Generate a non-speech timing fixture or inspect local test recordings.

Usage: python3 Tests/RecordingAlignmentAnalysis.py --tone /tmp/tone.wav
       python3 Tests/RecordingAlignmentAnalysis.py --recording /tmp/test-root
Add --render-dir /tmp/review-dir to write separate timeline-aligned WAVs for
local listening. The recording root is a temporary output from
RecordingHardwareCheck. The caller is responsible for deleting the fixture,
rendered audio, and recordings.
Only timing and correlation summaries are printed. Requires numpy and scipy.
"""
import argparse
import json
import math
from pathlib import Path
import subprocess
import tempfile
import warnings

import numpy as np
from scipy.io import wavfile
from scipy.signal import chirp, correlate, correlation_lags, resample_poly


def make_tone(path: Path) -> None:
    rate = 48000
    samples = np.zeros(int(rate * 1.7), dtype=np.float32)
    for start, duration, high in [(0.12, 0.12, 1900), (0.51, 0.09, 2400),
                                  (1.02, 0.16, 1600), (1.41, 0.10, 2800)]:
        count = int(duration * rate)
        time = np.arange(count) / rate
        pulse = chirp(time, f0=450, f1=high, t1=duration) * np.hanning(count) * 0.65
        begin = int(start * rate)
        samples[begin:begin + count] += pulse.astype(np.float32)
    wavfile.write(path, rate, np.int16(np.clip(samples, -1, 1) * 32767))


def analyze(root: Path, render_dir: Path | None = None) -> None:
    meeting = json.loads((root / "meetings.json").read_text())["meetings"][0]
    rate = 8000
    tracks = {}
    with tempfile.TemporaryDirectory(prefix="alignment-analysis-") as converted:
        for source in meeting["audio"]:
            output = np.zeros(rate * 6, dtype=np.float64)
            for index, chunk in enumerate(source["chunks"]):
                src = root / "audio" / chunk["relativePath"]
                dst = Path(converted) / f'{source["kind"]}-{index}.wav'
                subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16", "-c", "1",
                                str(src), str(dst)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                with warnings.catch_warnings():
                    warnings.simplefilter("ignore", wavfile.WavFileWarning)
                    source_rate, pcm = wavfile.read(dst)
                samples = np.asarray(pcm, dtype=float) / 32768
                if source_rate != rate:
                    divisor = math.gcd(source_rate, rate)
                    samples = resample_poly(samples, rate // divisor, source_rate // divisor)
                start = round(chunk["originalRange"]["start"] * rate)
                end = min(len(output), start + len(samples))
                if 0 <= start < end:
                    output[start:end] = samples[:end - start]
            tracks[source["kind"]] = output
    if not {"microphone", "application"} <= tracks.keys():
        raise ValueError("Both recording sources are required")
    if render_dir is not None:
        render_dir.mkdir(parents=True, exist_ok=False)
        for kind in ("microphone", "application"):
            wavfile.write(render_dir / f"{kind}.wav", rate,
                          np.int16(np.clip(tracks[kind], -1, 1) * 32767))
    for label, start, end in [("early", .35, 2.15), ("late", 2.15, 3.95), ("combined", .35, 3.95)]:
        mic = tracks["microphone"][round(start * rate):round(end * rate)]
        app = tracks["application"][round(start * rate):round(end * rate)]
        mic, app = mic - np.mean(mic), app - np.mean(app)
        cross = correlate(mic, app, mode="full", method="fft")
        lags = correlation_lags(len(mic), len(app), mode="full")
        mask = np.abs(lags) <= rate // 2
        cross, lags = cross[mask], lags[mask]
        peak = np.argmax(np.abs(cross))
        magnitude = np.linalg.norm(mic) * np.linalg.norm(app)
        if magnitude <= 1e-12:
            print(label, "unavailable: silent signal")
        else:
            print(label, "lag_ms", round(float(lags[peak]) * 1000 / rate, 2),
                  "correlation", round(float(cross[peak] / magnitude), 4))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    options = parser.add_mutually_exclusive_group(required=True)
    options.add_argument("--tone", type=Path)
    options.add_argument("--recording", type=Path)
    parser.add_argument("--render-dir", type=Path, help="New local directory for separate review WAVs")
    args = parser.parse_args()
    if args.tone and args.render_dir:
        parser.error("--render-dir requires --recording")
    if args.tone:
        make_tone(args.tone)
    else:
        analyze(args.recording, args.render_dir)
