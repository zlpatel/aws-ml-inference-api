#!/usr/bin/env python3
"""Download, checksum-verify, normalize, and split sentiment data for BlazingText."""

from __future__ import annotations

import argparse
import hashlib
import random
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

# Support both `python3 ml/prepare_dataset.py` and `import ml.prepare_dataset`
_REPO_ROOT = Path(__file__).resolve().parent.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from ml.text_norm import format_blazingtext_line  # noqa: E402

DOWNLOAD_TIMEOUT_SECONDS = 60
MAX_TAR_MEMBER_BYTES = 1_048_576
MAX_ZIP_FILE_BYTES = 10 * 1_048_576

DATASETS: dict[str, dict[str, str]] = {
    "imdb25k": {
        "url": "https://ai.stanford.edu/~amaas/data/sentiment/aclImdb_v1.tar.gz",
        "filename": "aclImdb_v1.tar.gz",
        "sha256": "c40f74a18d3b61f90feba1e17730e0d38e8b97c05fde7008942e91923d1658fe",
    },
    "uci3k": {
        "url": "https://archive.ics.uci.edu/static/public/331/sentiment+labelled+sentences.zip",
        "filename": "sentiment_labelled_sentences.zip",
        "sha256": "afc26626d710899948693e1a61405dce197f57ffa719fa1130d346b4cc095343",
    },
}

_UCI_FILES = frozenset(
    {
        "amazon_cells_labelled.txt",
        "yelp_labelled.txt",
        "imdb_labelled.txt",
    }
)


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
    """Download dataset archive with timeout, verify SHA-256, and clean up `.part` on failure."""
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


def _add_example(pos_lines: list[str], neg_lines: list[str], label: str, text: str) -> None:
    """Format and append a single labeled example to the matching polarity bucket."""
    try:
        formatted = format_blazingtext_line(label, text)
    except ValueError:
        return
    if label == "positive":
        pos_lines.append(formatted)
    else:
        neg_lines.append(formatted)


def parse_imdb_tar(archive_path: Path) -> tuple[list[str], list[str]]:
    """Extract labeled `train/pos` and `train/neg` reviews only, skipping `unsup/`."""
    pos_lines: list[str] = []
    neg_lines: list[str] = []

    with tarfile.open(archive_path, "r:gz") as tar:
        for member in tar.getmembers():
            if not member.isfile():
                continue
            normalized_name = member.name.removeprefix("./")
            parts = normalized_name.split("/")
            if len(parts) < 4 or parts[0] != "aclImdb" or parts[1] != "train":
                continue

            polarity = parts[2]
            if polarity not in ("pos", "neg"):
                # Explicitly skips `unsup/` and any auxiliary metadata files
                continue

            extracted = tar.extractfile(member)
            if extracted is None:
                continue
            raw_text = extracted.read(MAX_TAR_MEMBER_BYTES).decode("utf-8", errors="replace")
            label = "positive" if polarity == "pos" else "negative"
            _add_example(pos_lines, neg_lines, label, raw_text)

    return pos_lines, neg_lines


def parse_uci_zip(archive_path: Path) -> tuple[list[str], list[str]]:
    """Extract labeled sentences from UCI sentiment zip archive."""
    pos_lines: list[str] = []
    neg_lines: list[str] = []

    with zipfile.ZipFile(archive_path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            basename = Path(info.filename).name
            if basename not in _UCI_FILES:
                continue
            with zf.open(info, "r") as member_handle:
                raw_content = member_handle.read(MAX_ZIP_FILE_BYTES).decode("utf-8", errors="replace")
            for raw_line in raw_content.splitlines():
                if "\t" not in raw_line:
                    continue
                text, raw_label = raw_line.rsplit("\t", 1)
                raw_label = raw_label.strip()
                if raw_label not in ("0", "1"):
                    continue
                label = "positive" if raw_label == "1" else "negative"
                _add_example(pos_lines, neg_lines, label, text)

    return pos_lines, neg_lines


def stratified_split(
    pos_lines: list[str],
    neg_lines: list[str],
    train_ratio: float = 0.8,
    seed: int = 42,
) -> tuple[list[str], list[str]]:
    """Split positive and negative samples evenly into shuffled train/validation sets."""
    if not pos_lines or not neg_lines:
        raise ValueError("Both positive and negative samples must be non-empty")

    rng = random.Random(seed)
    pos_shuffled = list(pos_lines)
    neg_shuffled = list(neg_lines)
    rng.shuffle(pos_shuffled)
    rng.shuffle(neg_shuffled)

    pos_cut = max(1, min(len(pos_shuffled) - 1, int(len(pos_shuffled) * train_ratio)))
    neg_cut = max(1, min(len(neg_shuffled) - 1, int(len(neg_shuffled) * train_ratio)))

    train_lines = pos_shuffled[:pos_cut] + neg_shuffled[:neg_cut]
    val_lines = pos_shuffled[pos_cut:] + neg_shuffled[neg_cut:]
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
    archive_path = download_with_checksum(
        url=spec["url"],
        dest_path=cache_dir / spec["filename"],
        expected_sha256=spec["sha256"],
    )

    if dataset_name == "imdb25k":
        pos_lines, neg_lines = parse_imdb_tar(archive_path)
    else:
        pos_lines, neg_lines = parse_uci_zip(archive_path)

    train_lines, val_lines = stratified_split(pos_lines, neg_lines, seed=seed)

    output_dir.mkdir(parents=True, exist_ok=True)
    train_path = output_dir / "train.txt"
    val_path = output_dir / "validation.txt"
    train_path.write_text("\n".join(train_lines) + "\n", encoding="utf-8")
    val_path.write_text("\n".join(val_lines) + "\n", encoding="utf-8")
    return train_path, val_path, len(train_lines), len(val_lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prepare BlazingText sentiment dataset.")
    parser.add_argument(
        "--dataset",
        choices=sorted(DATASETS),
        default="imdb25k",
        help="Dataset preset to prepare (default: imdb25k).",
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
        help="Directory to cache downloaded dataset archives.",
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
