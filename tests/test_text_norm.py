"""Unit tests for shared text normalization, intent mapping, and train/serve parity."""

import importlib.util
import sys
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from ml.text_norm import INTENT_TO_CATEGORY, format_blazingtext_line, get_category, normalize_text  # noqa: E402


def _load_lambda_handler_module():
    handler_path = REPO_ROOT / "lambda" / "handler.py"
    spec = importlib.util.spec_from_file_location("lambda_handler_under_test", handler_path)
    module = importlib.util.module_from_spec(spec)
    assert spec is not None and spec.loader is not None
    spec.loader.exec_module(module)
    return module


class TestTextNorm(unittest.TestCase):
    def test_strips_html_br_tags_and_entities(self) -> None:
        raw = "Cannot cancel order!<br /><br />I didn&apos;t expect an extra fee &amp; need help."
        self.assertEqual(
            normalize_text(raw),
            "cannot cancel order i didn't expect an extra fee need help",
        )

    def test_strips_punctuation_and_collapses_whitespace(self) -> None:
        raw = "  HELP!!!   'Refund'   -- #12345   now... \n\t "
        self.assertEqual(normalize_text(raw), "help refund 12345 now")

    def test_empty_or_punctuation_only_returns_empty(self) -> None:
        self.assertEqual(normalize_text("   <br /> !!! --- "), "")

    def test_non_string_raises_type_error(self) -> None:
        with self.assertRaises(TypeError):
            normalize_text(123)  # type: ignore[arg-type]

    def test_format_blazingtext_line_and_category_mapping(self) -> None:
        line = format_blazingtext_line("cancel_order", "Please cancel my order!<br />Thanks.")
        self.assertEqual(line, "__label__cancel_order please cancel my order thanks")
        self.assertEqual(len(INTENT_TO_CATEGORY), 27)
        self.assertEqual(get_category("cancel_order"), "ORDER")
        self.assertEqual(get_category("get_refund"), "REFUND")
        self.assertEqual(get_category("unknown_intent"), "OTHER")

    def test_format_blazingtext_rejects_bad_label_or_empty_text(self) -> None:
        with self.assertRaises(ValueError):
            format_blazingtext_line("bad-label!", "ok")
        with self.assertRaises(ValueError):
            format_blazingtext_line("cancel_order", "!!!")

    def test_train_serve_parity(self) -> None:
        handler_mod = _load_lambda_handler_module()
        samples = [
            "Where is my refund?<br />Couldn't track it.",
            "Payment &amp; invoice failed... <p>Please check.</p>",
            "How do I update my shipping address?",
        ]
        for sample in samples:
            self.assertIs(handler_mod.normalize_text, normalize_text)
            train_tokens = format_blazingtext_line("get_refund", sample).split(" ", 1)[1]
            serve_tokens = handler_mod.normalize_text(sample)
            self.assertEqual(train_tokens, serve_tokens)


if __name__ == "__main__":
    unittest.main()
