"""Shared text normalization and intent-to-category mapping for training and inference."""

from __future__ import annotations

import html
import re

_HTML_TAG_RE = re.compile(r"<[^>]+>")
_NON_TOKEN_RE = re.compile(r"[^a-z0-9']+")
_EDGE_APOSTROPHE_RE = re.compile(r"(?:^|\s)'+|'+(?:\s|$)")
_WHITESPACE_RE = re.compile(r"\s+")
_LABEL_RE = re.compile(r"^[a-z0-9_]+$")

INTENT_TO_CATEGORY: dict[str, str] = {
    "cancel_order": "ORDER",
    "change_order": "ORDER",
    "change_shipping_address": "SHIPPING",
    "check_cancellation_fee": "CANCEL",
    "check_invoice": "INVOICE",
    "check_payment_methods": "PAYMENT",
    "check_refund_policy": "REFUND",
    "complaint": "FEEDBACK",
    "contact_customer_service": "CONTACT",
    "contact_human_agent": "CONTACT",
    "create_account": "ACCOUNT",
    "delete_account": "ACCOUNT",
    "delivery_options": "DELIVERY",
    "delivery_period": "DELIVERY",
    "edit_account": "ACCOUNT",
    "get_invoice": "INVOICE",
    "get_refund": "REFUND",
    "newsletter_subscription": "SUBSCRIPTION",
    "payment_issue": "PAYMENT",
    "place_order": "ORDER",
    "recover_password": "ACCOUNT",
    "registration_problems": "ACCOUNT",
    "review": "FEEDBACK",
    "set_up_shipping_address": "SHIPPING",
    "switch_account": "ACCOUNT",
    "track_order": "ORDER",
    "track_refund": "REFUND",
}


def get_category(intent: str) -> str:
    """Map a normalized support intent to its parent support routing category."""
    if not isinstance(intent, str):
        return "OTHER"
    return INTENT_TO_CATEGORY.get(intent.strip().lower(), "OTHER")


def normalize_text(text: str) -> str:
    """Normalize raw text into space-separated lowercase tokens.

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
    clean_label = label.strip().lower() if isinstance(label, str) else ""
    if not _LABEL_RE.match(clean_label):
        raise ValueError(f"Unsupported label {label!r}; expected lowercase [a-z0-9_]+")

    normalized = normalize_text(text)
    if not normalized:
        raise ValueError("Normalized text is empty")

    return f"__label__{clean_label} {normalized}"
