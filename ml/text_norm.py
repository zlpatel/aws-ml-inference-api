"""Shared text normalization for BlazingText training and Lambda inference.

Keeping one implementation guarantees zero train/serve tokenization skew.
"""

from __future__ import annotations

import html
import re

_HTML_TAG_RE = re.compile(r"<[^>]+>")
_NON_TOKEN_RE = re.compile(r"[^a-z0-9']+")
_EDGE_APOSTROPHE_RE = re.compile(r"(?:^|\s)'+|'+(?:\s|$)")
_WHITESPACE_RE = re.compile(r"\s+")

VALID_LABELS = frozenset({"positive", "negative"})


def normalize_text(text: str) -> str:
    """Normalize raw review text into space-separated lowercase tokens.

    Unescapes HTML entities, replaces HTML tags (including `<br />`) with spaces,
    lowercases, strips non-alphanumeric punctuation while preserving internal
    apostrophes (e.g., `don't`), and collapses whitespace.
    """
    if not isinstance(text, str):
        raise TypeError("text must be a str")

    cleaned = html.unescape(text)
    cleaned = _HTML_TAG_RE.sub(" ", cleaned)
    cleaned = cleaned.lower()
    cleaned = _NON_TOKEN_RE.sub(" ", cleaned)
    cleaned = _EDGE_APOSTROPHE_RE.sub(" ", cleaned)
    return _WHITESPACE_RE.sub(" ", cleaned).strip()


def format_blazingtext_line(label: str, text: str) -> str:
    """Format a labeled example for SageMaker BlazingText supervised mode."""
    if label not in VALID_LABELS:
        raise ValueError(f"Unsupported label {label!r}; expected one of {sorted(VALID_LABELS)}")

    normalized = normalize_text(text)
    if not normalized:
        raise ValueError("Normalized text is empty")

    return f"__label__{label} {normalized}"
