"""Fixture-based offline tests for Bitext CSV checksum validation, cleanup, parsing, and splitting."""

import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from ml.prepare_dataset import (  # noqa: E402
    compute_sha256,
    download_with_checksum,
    parse_bitext_csv,
    stratified_split,
    verify_sha256,
)


class TestPrepareDataset(unittest.TestCase):
    def test_verify_sha256_pass_and_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.bin"
            sample.write_bytes(b"ml-support-triage-checksum-test")
            expected = compute_sha256(sample)
            verify_sha256(sample, expected)
            with self.assertRaises(ValueError):
                verify_sha256(sample, "0" * 64)

    def test_download_with_checksum_cleans_up_part_file_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "cache" / "bitext.csv"
            part = dest.with_suffix(dest.suffix + ".part")

            class _FakeResponse(io.BytesIO):
                def __enter__(self):
                    return self

                def __exit__(self, *_args):
                    self.close()

            with patch("ml.prepare_dataset.urllib.request.urlopen", return_value=_FakeResponse(b"corrupt-bytes")):
                with self.assertRaises(ValueError):
                    download_with_checksum("https://example.invalid/bitext.csv", dest, "0" * 64)

            self.assertFalse(part.exists(), "Stale .part file must be removed on checksum failure")
            self.assertFalse(dest.exists())

    def test_parse_bitext_csv_groups_by_intent_and_skips_empty_rows(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            csv_path = Path(tmp) / "bitext.csv"
            csv_path.write_text(
                "flags,instruction,category,intent,response\n"
                'BL,"Need to cancel my order!<br />Help",ORDER,cancel_order,"Sure"\n'
                'BL,"Where is my refund?",REFUND,get_refund,"Checking"\n'
                'BL,"!!!",REFUND,get_refund,"Empty normalized text skipped"\n',
                encoding="utf-8",
            )

            grouped = parse_bitext_csv(csv_path)
            self.assertEqual(sorted(grouped), ["cancel_order", "get_refund"])
            self.assertEqual(grouped["cancel_order"], ["__label__cancel_order need to cancel my order help"])
            self.assertEqual(grouped["get_refund"], ["__label__get_refund where is my refund"])

    def test_parse_bitext_csv_requires_expected_columns(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            csv_path = Path(tmp) / "bad.csv"
            csv_path.write_text("col_a,col_b\nfoo,bar\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                parse_bitext_csv(csv_path)

    def test_stratified_split_is_deterministic_and_balanced_across_classes(self) -> None:
        grouped = {
            "cancel_order": [f"__label__cancel_order cancel {i}" for i in range(10)],
            "get_refund": [f"__label__get_refund refund {i}" for i in range(10)],
            "payment_issue": [f"__label__payment_issue pay {i}" for i in range(10)],
        }
        train_a, val_a = stratified_split(grouped, train_ratio=0.8, seed=42)
        train_b, val_b = stratified_split(grouped, train_ratio=0.8, seed=42)

        self.assertEqual(train_a, train_b)
        self.assertEqual(val_a, val_b)
        self.assertEqual(len(train_a), 24)
        self.assertEqual(len(val_a), 6)
        for intent in grouped:
            self.assertEqual(sum(1 for x in val_a if x.startswith(f"__label__{intent} ")), 2)


if __name__ == "__main__":
    unittest.main()
