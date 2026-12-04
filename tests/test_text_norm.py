"""Unit tests for shared text normalization and train/serve parity."""

import importlib.util
import sys
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from ml.prepare_dataset import format_blazingtext_line  # noqa: E402
from ml.text_norm import normalize_text  # noqa: E402


def _load_lambda_handler_module():
    handler_path = REPO_ROOT / "lambda" / "handler.py"
    spec = importlib.util.spec_from_file_location("lambda_handler_under_test", handler_path)
    module = importlib.util.module_from_spec(spec)
    assert spec is not None and spec.loader is not None
    spec.loader.exec_module(module)
    return module


class TestTextNorm(unittest.TestCase):
    def test_strips_html_br_tags_and_entities(self) -> None:
        raw = "Great story!<br /><br />I didn&apos;t expect the ending &amp; loved it."
        self.assertEqual(
            normalize_text(raw),
            "great story i didn't expect the ending loved it",
        )

    def test_strips_punctuation_and_collapses_whitespace(self) -> None:
        raw = "  WOW!!!   'Amazing'   -- 10/10   work... \n\t "
        self.assertEqual(normalize_text(raw), "wow amazing 10 10 work")

    def test_empty_or_punctuation_only_returns_empty(self) -> None:
        self.assertEqual(normalize_text("   <br /> !!! --- "), "")

    def test_non_string_raises_type_error(self) -> None:
        with self.assertRaises(TypeError):
            normalize_text(123)  # type: ignore[arg-type]

    def test_format_blazingtext_line(self) -> None:
        line = format_blazingtext_line("positive", "Loved it!<br />Superb.")
        self.assertEqual(line, "__label__positive loved it superb")

    def test_format_blazingtext_rejects_bad_label_or_empty_text(self) -> None:
        with self.assertRaises(ValueError):
            format_blazingtext_line("neutral", "ok")
        with self.assertRaises(ValueError):
            format_blazingtext_line("positive", "!!!")

    def test_train_serve_parity(self) -> None:
        handler_mod = _load_lambda_handler_module()
        samples = [
            "Fantastic pacing!<br />Couldn't stop smiling.",
            "Terrible &amp; slow... <p>Skip this.</p>",
            "Solid 9/10 effort, though slightly long.",
        ]
        for sample in samples:
            self.assertIs(handler_mod.normalize_text, normalize_text)
            train_tokens = format_blazingtext_line("positive", sample).split(" ", 1)[1]
            serve_tokens = handler_mod.normalize_text(sample)
            self.assertEqual(train_tokens, serve_tokens)


if __name__ == "__main__":
    unittest.main()
