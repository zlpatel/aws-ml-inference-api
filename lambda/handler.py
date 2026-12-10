"""AWS Lambda inference proxy for SageMaker BlazingText customer support ticket triage."""

from __future__ import annotations

import base64
import binascii
import json
import logging
import os
import time
from typing import Any

try:
    import boto3 as _boto3
    from botocore.config import Config as _BotocoreConfig
    from botocore.exceptions import (
        BotoCoreError,
        ClientError,
        ConnectTimeoutError,
        ReadTimeoutError,
    )
except ImportError:  # Offline test environment without boto3/botocore installed
    _boto3 = None
    _BotocoreConfig = None

    class BotoCoreError(Exception):
        """Fallback BotoCoreError when botocore is absent in offline tests."""

    class ClientError(Exception):
        """Fallback ClientError when botocore is absent in offline tests."""

        def __init__(self, error_response: dict[str, Any] | None = None, operation_name: str = "") -> None:
            super().__init__(operation_name)
            self.response = error_response or {}

    class ConnectTimeoutError(BotoCoreError):
        """Fallback ConnectTimeoutError when botocore is absent in offline tests."""

    class ReadTimeoutError(BotoCoreError):
        """Fallback ReadTimeoutError when botocore is absent in offline tests."""

try:
    from text_norm import get_category, normalize_text
except ImportError:  # Local unit test import path from repository root
    from ml.text_norm import get_category, normalize_text

logger = logging.getLogger(__name__)
logger.setLevel(logging.INFO)

MAX_TEXT_LENGTH = 2000
TOP_K = 3
_SAGEMAKER_CONFIG = (
    _BotocoreConfig(
        connect_timeout=5,
        read_timeout=20,
        retries={"max_attempts": 2, "mode": "standard"},
    )
    if _BotocoreConfig is not None
    else None
)
_sagemaker_client: Any = None


def _get_sagemaker_client() -> Any:
    """Lazily construct the SageMaker Runtime client (service-plane stdout logs only)."""
    global _sagemaker_client
    if _sagemaker_client is None:
        if _boto3 is None:
            raise RuntimeError("boto3 is not available")
        _sagemaker_client = _boto3.client("sagemaker-runtime", config=_SAGEMAKER_CONFIG)
    return _sagemaker_client


def _json_response(
    status_code: int,
    payload: dict[str, Any],
    extra_headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Build an API Gateway HTTP API v2 JSON response."""
    headers = {
        "Content-Type": "application/json",
        "Cache-Control": "no-store",
    }
    if extra_headers:
        headers.update(extra_headers)
    return {
        "statusCode": status_code,
        "headers": headers,
        "body": json.dumps(payload),
    }


def _extract_request_id(event: dict[str, Any], context: Any) -> str:
    """Return a non-empty request correlation identifier."""
    if context is not None and getattr(context, "aws_request_id", None):
        return str(context.aws_request_id)
    req_ctx = event.get("requestContext") or {}
    return str(req_ctx.get("requestId") or "local-request")


def _parse_body(event: dict[str, Any]) -> dict[str, Any]:
    """Decode and parse the API Gateway JSON request body."""
    raw_body = event.get("body")
    if raw_body is None or raw_body == "":
        raise ValueError("Request body is required")

    if isinstance(raw_body, dict):
        return raw_body

    if not isinstance(raw_body, str):
        raise ValueError("Request body must be a JSON object")

    if event.get("isBase64Encoded"):
        try:
            raw_body = base64.b64decode(raw_body, validate=True).decode("utf-8")
        except (binascii.Error, UnicodeDecodeError, ValueError) as exc:
            raise ValueError("Invalid base64 request body") from exc

    try:
        parsed = json.loads(raw_body)
    except json.JSONDecodeError as exc:
        raise ValueError("Request body must be valid JSON") from exc

    if not isinstance(parsed, dict):
        raise ValueError("JSON body must be an object")
    return parsed


def _parse_blazingtext_response(
    raw_bytes: bytes,
) -> tuple[str, str, float, str, list[dict[str, Any]]]:
    """Parse BlazingText top-k JSON output into intent, category, confidence, raw_label, top_predictions."""
    try:
        predictions = json.loads(raw_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise RuntimeError("Malformed prediction payload from SageMaker") from exc

    if not isinstance(predictions, list) or not predictions:
        raise RuntimeError("Empty prediction list from SageMaker")

    first = predictions[0]
    labels = first.get("label") if isinstance(first, dict) else None
    probs = first.get("prob") if isinstance(first, dict) else None
    if not isinstance(labels, list) or not labels or not isinstance(probs, list) or not probs:
        raise RuntimeError("Missing label or probability in SageMaker output")

    top_predictions: list[dict[str, Any]] = []
    for raw_lbl, raw_prob in zip(labels[:TOP_K], probs[:TOP_K]):
        lbl_str = str(raw_lbl)
        intent = lbl_str.removeprefix("__label__").strip().lower()
        top_predictions.append(
            {
                "intent": intent,
                "category": get_category(intent),
                "confidence": round(float(raw_prob), 6),
            }
        )

    primary = top_predictions[0]
    return (
        primary["intent"],
        primary["category"],
        primary["confidence"],
        str(labels[0]),
        top_predictions,
    )


def lambda_handler(event: dict[str, Any], context: Any = None) -> dict[str, Any]:
    """Validate input, enforce cost-saving suspension gate, and invoke SageMaker."""
    request_id = _extract_request_id(event or {}, context)

    try:
        if os.getenv("ENDPOINT_SUSPENDED", "false").strip().lower() == "true":
            logger.info("request_id=%s status=503 reason=endpoint_suspended", request_id)
            return _json_response(
                503,
                {
                    "status": "suspended",
                    "message": "Inference endpoint is suspended to save cost. Run deploy.sh --resume-cost-only to resume.",
                    "request_id": request_id,
                },
            )

        endpoint_name = os.getenv("ENDPOINT_NAME", "").strip()
        if not endpoint_name:
            logger.error("request_id=%s status=502 reason=missing_endpoint_name", request_id)
            return _json_response(
                502,
                {
                    "error": "Inference endpoint is not configured",
                    "request_id": request_id,
                },
            )

        try:
            payload = _parse_body(event or {})
            raw_text = payload.get("text")
            if not isinstance(raw_text, str):
                raise ValueError("Field 'text' must be a string")
            stripped = raw_text.strip()
            if not stripped:
                raise ValueError("Field 'text' must not be empty")
            if len(stripped) > MAX_TEXT_LENGTH:
                raise ValueError(f"Field 'text' exceeds maximum length of {MAX_TEXT_LENGTH} characters")

            clean_text = normalize_text(stripped)
            if not clean_text:
                raise ValueError("Field 'text' contains no valid alphanumeric tokens after normalization")
        except ValueError as exc:
            logger.info("request_id=%s status=400 reason=%s", request_id, exc)
            return _json_response(400, {"error": str(exc), "request_id": request_id})

        started = time.monotonic()
        try:
            client = _get_sagemaker_client()
            response = client.invoke_endpoint(
                EndpointName=endpoint_name,
                ContentType="application/json",
                Accept="application/json",
                Body=json.dumps(
                    {"instances": [clean_text], "configuration": {"k": TOP_K}}
                ).encode("utf-8"),
            )
            raw_result = response["Body"].read()
            intent, category, confidence, raw_label, top_predictions = _parse_blazingtext_response(raw_result)
        except (ReadTimeoutError, ConnectTimeoutError) as exc:
            logger.warning("request_id=%s status=504 error=%s", request_id, type(exc).__name__)
            return _json_response(
                504,
                {"error": "SageMaker inference request timed out", "request_id": request_id},
            )
        except ClientError as exc:
            error_code = str((getattr(exc, "response", None) or {}).get("Error", {}).get("Code", ""))
            if error_code == "ThrottlingException":
                logger.warning("request_id=%s status=429 error=ThrottlingException", request_id)
                return _json_response(
                    429,
                    {"error": "Inference endpoint throttled; retry shortly", "request_id": request_id},
                    extra_headers={"Retry-After": "5"},
                )
            if error_code == "ModelNotReadyException":
                logger.warning("request_id=%s status=503 error=ModelNotReadyException", request_id)
                return _json_response(
                    503,
                    {"error": "Inference model warming up; retry shortly", "request_id": request_id},
                    extra_headers={"Retry-After": "5"},
                )
            logger.error("request_id=%s status=502 error=ClientError code=%s", request_id, error_code or "unknown")
            return _json_response(
                502,
                {"error": "Upstream inference service failed", "request_id": request_id},
            )
        except (BotoCoreError, RuntimeError, KeyError, TypeError, ValueError) as exc:
            logger.error("request_id=%s status=502 error=%s", request_id, type(exc).__name__)
            return _json_response(
                502,
                {"error": "Upstream inference service failed", "request_id": request_id},
            )

        latency_ms = round((time.monotonic() - started) * 1000, 2)
        logger.info(
            "request_id=%s status=200 category=%s intent=%s confidence=%.4f latency_ms=%.2f",
            request_id,
            category,
            intent,
            confidence,
            latency_ms,
        )
        return _json_response(
            200,
            {
                "intent": intent,
                "category": category,
                "confidence": confidence,
                "top_predictions": top_predictions,
                "raw_label": raw_label,
                "latency_ms": latency_ms,
                "request_id": request_id,
            },
        )
    except Exception as exc:
        logger.exception("request_id=%s status=500 unexpected=%s", request_id, type(exc).__name__)
        return _json_response(
            500,
            {"error": "Internal server error", "request_id": request_id},
        )
