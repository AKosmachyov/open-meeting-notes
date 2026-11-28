"""Opt-in, offline comparison on private slices from SavedVoiceRecordingProbe.

Requires SpeechBrain, PyTorch, torchaudio and soundfile, plus a pre-downloaded
ECAPA model directory. Cluster agreement is NOT verified identity accuracy.
"""
import json
import sys
import time
from pathlib import Path

import numpy as np
import soundfile as sf
import torch
from speechbrain.inference.speaker import EncoderClassifier


def report(name, rows, vectors):
    references = [i for i, row in enumerate(rows) if row["example"] == 0]
    probes = [i for i, row in enumerate(rows) if row["example"] != 0]
    agreements, own_scores = 0, []
    for probe in probes:
        scores = [(float(np.dot(vectors[probe], vectors[ref])), ref) for ref in references]
        _, best = max(scores)
        agreements += rows[best]["cluster"] == rows[probe]["cluster"]
        own_scores.append(next(score for score, ref in scores if rows[ref]["cluster"] == rows[probe]["cluster"]))
    print(f"{name}: references={len(references)} probes={len(probes)} cluster_agreement={agreements}/{len(probes)} "
          f"within_cluster_cosine_mean={np.mean(own_scores):.4f} min={min(own_scores):.4f}")


def main():
    rows = json.loads(Path(sys.argv[1]).read_text())
    model_dir = Path(sys.argv[2]).resolve()
    torch.set_num_threads(4)
    started = time.monotonic()
    model = EncoderClassifier.from_hparams(source=str(model_dir), savedir=str(model_dir / "prepared"),
        overrides={"pretrained_path": str(model_dir)}, run_opts={"device": "cpu"})
    load_time = time.monotonic() - started
    vectors = []
    started = time.monotonic()
    for row in rows:
        audio, rate = sf.read(row["path"], dtype="float32")
        assert rate == 16000 and audio.ndim == 1 and 32000 <= len(audio) <= 160000
        with torch.inference_mode():
            vector = model.encode_batch(torch.from_numpy(audio).unsqueeze(0)).reshape(-1).cpu().numpy()
        assert len(vector) == 192 and np.isfinite(vector).all() and np.linalg.norm(vector) > 0
        vectors.append(vector / np.linalg.norm(vector))
    print(f"ECAPA CPU load_seconds={load_time:.3f} inference_seconds={time.monotonic() - started:.3f} slices={len(rows)}")
    report("WeSpeaker Core ML", rows, [np.asarray(row["vector"]) for row in rows])
    report("SpeechBrain ECAPA CPU", rows, vectors)


if __name__ == "__main__":
    main()
