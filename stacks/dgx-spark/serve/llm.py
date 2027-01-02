#!/usr/bin/env python3
"""Merge an output-layer LoRA into the model snapshot, then exec `vllm serve`.

Qwen4-35B-A3B mixes Chinese, Japanese and other scripts into Korean text. The adapter
corrects only `lm_head`. Merging it keeps vLLM's fused kernels and the base model name,
which runtime LoRA serving would not. Every other file stays a link to the Hugging Face
cache, so the merged copy costs one weight shard.

Usage: llm.py MODEL ADAPTER [vllm serve options...]
"""

import json
import os
import shutil
import sys
from pathlib import Path

MERGED_ROOT = Path("/root/.cache/huggingface/dgx-spark-merged")
HEAD = "lm_head.weight"


def merge_head(base: Path, shard: str, adapter: Path, destination: Path) -> None:
    from safetensors import safe_open
    from safetensors.torch import save_file

    config = json.loads((adapter / "adapter_config.json").read_text())
    if config["target_modules"] != ["lm_head"]:
        raise ValueError(f"the adapter must change only lm_head: {config['target_modules']}")
    with safe_open(adapter / "adapter_model.safetensors", "pt") as source:
        delta = {key.split(".lora_")[1][0]: source.get_tensor(key).float() for key in source.keys()}
    with safe_open(base / shard, "pt") as source:
        metadata = source.metadata()
        tensors = {key: source.get_tensor(key) for key in source.keys()}
    head = tensors[HEAD]
    # A quantized head cannot take the delta; only floating-point weights can.
    if not head.is_floating_point() or any(key.startswith("lm_head.") and key != HEAD for key in tensors):
        raise ValueError("the checkpoint must keep lm_head unquantized")
    tensors[HEAD] = (head.float() + config["lora_alpha"] / config["r"] * (delta["B"] @ delta["A"])).to(head.dtype)
    save_file(tensors, destination, metadata=metadata)


def prepare(base: Path, adapter: Path, root: Path, merge=merge_head) -> Path:
    """Return the merged model directory for this pair of snapshots, building it if needed."""
    # Snapshot directories are named after the commit, so a new revision gets a new directory.
    target = root / f"{base.name[:12]}-{adapter.parent.name[:12]}"
    if target.is_dir():
        return target
    shard = json.loads((base / "model.safetensors.index.json").read_text())["weight_map"][HEAD]
    building = root / "building"
    shutil.rmtree(building, ignore_errors=True)
    building.mkdir(parents=True)
    building = building.resolve()
    for source in base.iterdir():
        if source.is_file() and source.name != shard:
            (building / source.name).symlink_to(os.path.relpath(source.resolve(), building))
    merge(base, shard, adapter, building / shard)
    building.rename(target.resolve())
    for stale in root.iterdir():
        if stale != target:
            shutil.rmtree(stale)
    return target


def main() -> None:
    from huggingface_hub import snapshot_download

    model, adapter, *options = sys.argv[1:]
    merged = prepare(Path(snapshot_download(model)), Path(snapshot_download(adapter)) / "peft", MERGED_ROOT)
    print(f"Serving {model} with {adapter} merged: {merged}", flush=True)
    os.execvp("vllm", ["vllm", "serve", str(merged), *options])


if __name__ == "__main__":
    main()
