"""Local public-dataset feasibility check; prints aggregates, never audio or vectors."""
import resource
import sys
import time
from pathlib import Path

import numpy as np
import soundfile as sf
import torch
from huggingface_hub import snapshot_download
from speechbrain.inference.speaker import EncoderClassifier

MODEL_ID = "speechbrain/spkrec-ecapa-voxceleb"
REVISION = "0f99f2d0ebe89ac095bcc5903c4dd8f72b367286"


def main():
    if len(sys.argv) != 3:
        raise ValueError("expected manifest and temporary model directory")
    manifest, model_dir = Path(sys.argv[1]), Path(sys.argv[2])
    snapshot_download(
        repo_id=MODEL_ID, revision=REVISION, local_dir=model_dir, token=False,
        allow_patterns=["hyperparams.yaml", "embedding_model.ckpt", "mean_var_norm_emb.ckpt", "classifier.ckpt", "label_encoder.txt"],
    )
    torch.set_num_threads(4)
    started = time.monotonic()
    model = EncoderClassifier.from_hparams(
        source=str(model_dir), savedir=str(model_dir / "prepared"),
        overrides={"pretrained_path": str(model_dir)}, run_opts={"device": "cpu"},
    )
    load = time.monotonic() - started
    vectors = []
    inference = 0.0
    for line in manifest.read_text().splitlines():
        speaker, chapter, path = line.split("\t")
        audio, rate = sf.read(path, dtype="float32", always_2d=False)
        if rate != 16000 or audio.ndim != 1 or len(audio) < 32000:
            raise ValueError("unexpected sample")
        samples = torch.from_numpy(audio[:160000]).unsqueeze(0)
        started = time.monotonic()
        with torch.inference_mode():
            embedding = model.encode_batch(samples).reshape(-1).cpu().numpy()
        inference += time.monotonic() - started
        norm = np.linalg.norm(embedding)
        if len(embedding) != 192 or not np.all(np.isfinite(embedding)) or norm <= 0:
            raise ValueError("invalid embedding")
        vectors.append((speaker, chapter, embedding / norm))
    same, different = [], []
    for i, (speaker, chapter, embedding) in enumerate(vectors):
        for other, other_chapter, other_embedding in vectors[i + 1:]:
            score = float(np.dot(embedding, other_embedding))
            if speaker == other:
                if chapter != other_chapter:
                    same.append(score)
            else:
                different.append(score)
    if not same or not different:
        raise ValueError("no comparison pairs")
    print(f"files={len(vectors)} speakers={len({v[0] for v in vectors})} same_cross_chapter_pairs={len(same)} different_pairs={len(different)}")
    print(f"same_mean={np.mean(same):.6f} same_min={min(same):.6f} different_mean={np.mean(different):.6f} different_max={max(different):.6f}")
    print(f"load_seconds={load:.6f} total_embed_seconds={inference:.6f} peak_process_rss_bytes={resource.getrusage(resource.RUSAGE_SELF).ru_maxrss}")


if __name__ == "__main__":
    main()
