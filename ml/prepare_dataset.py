#!/usr/bin/env python3
"""Download, checksum-verify, normalize, and split Bitext 27k support tickets for BlazingText."""

from __future__ import annotations

import argparse
import csv
import hashlib
import random
import sys
import urllib.request
from pathlib import Path

# Support both `python3 ml/prepare_dataset.py` and `import ml.prepare_dataset`
_REPO_ROOT = Path(__file__).resolve().parent.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from ml.text_norm import format_blazingtext_line  # noqa: E402

DOWNLOAD_TIMEOUT_SECONDS = 60

DATASETS: dict[str, dict[str, str]] = {
    "bitext27k": {
        "url": "https://huggingface.co/datasets/bitext/Bitext-customer-support-llm-chatbot-training-dataset/resolve/main/Bitext_Sample_Customer_Support_Training_Dataset_27K_responses-v11.csv",
        "filename": "bitext_support_27k.csv",
        "sha256": "6f81102b0100b97b8468eb04368033a23206bf1fde9d53500d5806ec1001a434",
    },
}


def compute_sha256(file_path: Path) -> str:
    """Compute SHA-256 hex digest for a local file."""
    digest = hashlib.sha256()
    with file_path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_sha256(file_path: Path, expected_sha256: str) -> None:
    """Verify file integrity against a pinned SHA-256 checksum."""
    actual = compute_sha256(file_path)
    if actual.lower() != expected_sha256.lower():
        raise ValueError(
            f"SHA-256 mismatch for {file_path.name}: expected {expected_sha256}, got {actual}"
        )


def download_with_checksum(url: str, dest_path: Path, expected_sha256: str) -> Path:
    """Download dataset file with timeout, verify SHA-256, and clean up `.part` on failure."""
    dest_path.parent.mkdir(parents=True, exist_ok=True)
    if dest_path.exists():
        try:
            verify_sha256(dest_path, expected_sha256)
            return dest_path
        except ValueError:
            dest_path.unlink()

    tmp_path = dest_path.with_suffix(dest_path.suffix + ".part")
    try:
        with urllib.request.urlopen(url, timeout=DOWNLOAD_TIMEOUT_SECONDS) as resp:
            with tmp_path.open("wb") as out_handle:
                for chunk in iter(lambda: resp.read(65536), b""):
                    out_handle.write(chunk)
        verify_sha256(tmp_path, expected_sha256)
        tmp_path.replace(dest_path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink()
    return dest_path


def _add_example(grouped: dict[str, list[str]], label: str, text: str) -> None:
    """Format and append a single labeled example to its intent bucket."""
    clean_label = label.strip().lower() if isinstance(label, str) else ""
    try:
        formatted = format_blazingtext_line(clean_label, text)
    except ValueError:
        return
    grouped.setdefault(clean_label, []).append(formatted)


def parse_bitext_csv(csv_path: Path) -> dict[str, list[str]]:
    """Extract `instruction` and `intent` columns from Bitext CSV into per-intent buckets."""
    grouped: dict[str, list[str]] = {}
    with csv_path.open("r", encoding="utf-8", errors="replace", newline="") as handle:
        reader = csv.DictReader(handle)
        if not reader.fieldnames or "instruction" not in reader.fieldnames or "intent" not in reader.fieldnames:
            raise ValueError("CSV must contain 'instruction' and 'intent' columns")
        for row in reader:
            _add_example(grouped, row.get("intent", ""), row.get("instruction", ""))
    return grouped


def stratified_split(
    grouped_lines: dict[str, list[str]],
    train_ratio: float = 0.8,
    seed: int = 42,
) -> tuple[list[str], list[str]]:
    """Split multi-class intent buckets evenly into shuffled train/validation sets."""
    if len(grouped_lines) < 2:
        raise ValueError("At least two intent classes are required")

    rng = random.Random(seed)
    train_lines: list[str] = []
    val_lines: list[str] = []

    for label in sorted(grouped_lines):
        items = list(grouped_lines[label])
        if len(items) < 2:
            raise ValueError(f"Class {label!r} must have at least 2 examples for stratified split")
        rng.shuffle(items)
        cut = max(1, min(len(items) - 1, int(len(items) * train_ratio)))
        train_lines.extend(items[:cut])
        val_lines.extend(items[cut:])

    rng.shuffle(train_lines)
    rng.shuffle(val_lines)
    return train_lines, val_lines


def prepare_dataset(
    dataset_name: str,
    output_dir: Path,
    cache_dir: Path,
    seed: int = 42,
) -> tuple[Path, Path, int, int]:
    """Fetch, verify, normalize, and write `train.txt` and `validation.txt`."""
    if dataset_name not in DATASETS:
        raise ValueError(f"Unknown dataset {dataset_name!r}; expected one of {sorted(DATASETS)}")

    spec = DATASETS[dataset_name]
    csv_path = download_with_checksum(
        url=spec["url"],
        dest_path=cache_dir / spec["filename"],
        expected_sha256=spec["sha256"],
    )

    grouped = parse_bitext_csv(csv_path)
    train_lines, val_lines = stratified_split(grouped, seed=seed)

    output_dir.mkdir(parents=True, exist_ok=True)
    train_path = output_dir / "train.txt"
    val_path = output_dir / "validation.txt"
    train_path.write_text("\n".join(train_lines) + "\n", encoding="utf-8")
    val_path.write_text("\n".join(val_lines) + "\n", encoding="utf-8")
    return train_path, val_path, len(train_lines), len(val_lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prepare BlazingText customer support dataset.")
    parser.add_argument(
        "--dataset",
        choices=sorted(DATASETS),
        default="bitext27k",
        help="Dataset preset to prepare (default: bitext27k).",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=Path("data"),
        help="Directory to write train.txt and validation.txt.",
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=Path("data/cache"),
        help="Directory to cache downloaded dataset files.",
    )
    parser.add_argument("--seed", type=int, default=42, help="Random seed for split.")
    args = parser.parse_args(argv)

    train_path, val_path, train_count, val_count = prepare_dataset(
        dataset_name=args.dataset,
        output_dir=args.output_dir,
        cache_dir=args.cache_dir,
        seed=args.seed,
    )
    print(
        f"Prepared dataset={args.dataset}: train={train_count} ({train_path}), "
        f"validation={val_count} ({val_path})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
