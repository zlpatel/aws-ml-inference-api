"""Fixture-based offline tests for dataset checksum validation, cleanup, parsing, and splitting."""

import io
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from ml.prepare_dataset import (  # noqa: E402
    compute_sha256,
    download_with_checksum,
    parse_imdb_tar,
    parse_uci_zip,
    stratified_split,
    verify_sha256,
)


def _add_tar_text(tar: tarfile.TarFile, member_name: str, text: str) -> None:
    data = text.encode("utf-8")
    info = tarfile.TarInfo(name=member_name)
    info.size = len(data)
    tar.addfile(info, io.BytesIO(data))


class TestPrepareDataset(unittest.TestCase):
    def test_verify_sha256_pass_and_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.bin"
            sample.write_bytes(b"ml-capstone-checksum-test")
            expected = compute_sha256(sample)
            verify_sha256(sample, expected)
            with self.assertRaises(ValueError):
                verify_sha256(sample, "0" * 64)

    def test_download_with_checksum_cleans_up_part_file_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "cache" / "archive.tar.gz"
            part = dest.with_suffix(dest.suffix + ".part")

            class _FakeResponse(io.BytesIO):
                def __enter__(self):
                    return self

                def __exit__(self, *_args):
                    self.close()

            with patch("ml.prepare_dataset.urllib.request.urlopen", return_value=_FakeResponse(b"corrupt-bytes")):
                with self.assertRaises(ValueError):
                    download_with_checksum("https://example.invalid/archive.tar.gz", dest, "0" * 64)

            self.assertFalse(part.exists(), "Stale .part file must be removed on checksum failure")
            self.assertFalse(dest.exists())

    def test_parse_imdb_tar_reads_train_pos_neg_and_skips_unsup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tar_path = Path(tmp) / "aclImdb_v1.tar.gz"
            with tarfile.open(tar_path, "w:gz") as tar:
                for i in range(5):
                    _add_tar_text(tar, f"./aclImdb/train/pos/{i}_9.txt", f"Loved part {i}<br />Brilliant!")
                    _add_tar_text(tar, f"aclImdb/train/neg/{i}_2.txt", f"Hated part {i}<br />Awful.")
                _add_tar_text(tar, "aclImdb/train/unsup/99_0.txt", "Unsupervised sentinel_unsup_token review")
                _add_tar_text(tar, "aclImdb/test/pos/10_9.txt", "Test sentinel_test_token review")

            pos, neg = parse_imdb_tar(tar_path)
            self.assertEqual(len(pos), 5)
            self.assertEqual(len(neg), 5)
            self.assertTrue(all(line.startswith("__label__positive ") for line in pos))
            self.assertTrue(all(line.startswith("__label__negative ") for line in neg))
            combined = "\n".join(pos + neg)
            self.assertNotIn("<br", combined)
            self.assertNotIn("sentinel_unsup_token", combined)
            self.assertNotIn("sentinel_test_token", combined)

    def test_parse_uci_zip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            zip_path = Path(tmp) / "uci.zip"
            with zipfile.ZipFile(zip_path, "w") as zf:
                zf.writestr(
                    "sentiment labelled sentences/yelp_labelled.txt",
                    "Great food!\t1\nBad service.\t0\nIgnored malformed line\n",
                )
                zf.writestr(
                    "sentiment labelled sentences/readme.txt",
                    "Should be ignored\t1\n",
                )

            pos, neg = parse_uci_zip(zip_path)
            self.assertEqual(pos, ["__label__positive great food"])
            self.assertEqual(neg, ["__label__negative bad service"])

    def test_stratified_split_is_deterministic_and_balanced(self) -> None:
        pos = [f"__label__positive good {i}" for i in range(10)]
        neg = [f"__label__negative bad {i}" for i in range(10)]
        train_a, val_a = stratified_split(pos, neg, train_ratio=0.8, seed=42)
        train_b, val_b = stratified_split(pos, neg, train_ratio=0.8, seed=42)

        self.assertEqual(train_a, train_b)
        self.assertEqual(val_a, val_b)
        self.assertEqual(len(train_a), 16)
        self.assertEqual(len(val_a), 4)
        self.assertEqual(sum(1 for x in val_a if x.startswith("__label__positive ")), 2)
        self.assertEqual(sum(1 for x in val_a if x.startswith("__label__negative ")), 2)


if __name__ == "__main__":
    unittest.main()
