"""Unit tests for Lambda handler validation, 503 gate, top-k intent/category mapping, and errors."""

import base64
import importlib.util
import io
import json
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

try:
    from botocore.exceptions import BotoCoreError, ClientError, ReadTimeoutError

    _HAS_BOTOCORE = True
except ImportError:
    BotoCoreError = None  # type: ignore[assignment,misc]
    ClientError = None  # type: ignore[assignment,misc]
    ReadTimeoutError = None  # type: ignore[assignment,misc]
    _HAS_BOTOCORE = False

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))


def _load_handler():
    handler_path = REPO_ROOT / "lambda" / "handler.py"
    spec = importlib.util.spec_from_file_location("lambda_handler_test_mod", handler_path)
    module = importlib.util.module_from_spec(spec)
    assert spec is not None and spec.loader is not None
    spec.loader.exec_module(module)
    return module


class _FakeContext:
    aws_request_id = "req-1234"


class TestLambdaHandler(unittest.TestCase):
    def setUp(self) -> None:
        self.handler = _load_handler()
        self._env_backup = dict(os.environ)
        os.environ["ENDPOINT_NAME"] = "test-inference-endpoint"
        os.environ["ENDPOINT_SUSPENDED"] = "false"
        self.handler._sagemaker_client = None

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self._env_backup)

    def _make_client_error(self, code: str, message: str = "boom") -> Exception:
        err_cls = ClientError if _HAS_BOTOCORE else self.handler.ClientError
        return err_cls({"Error": {"Code": code, "Message": message}}, "InvokeEndpoint")

    def test_returns_503_when_endpoint_suspended(self) -> None:
        os.environ["ENDPOINT_SUSPENDED"] = "true"
        with patch.object(self.handler, "_get_sagemaker_client") as mock_get:
            res = self.handler.lambda_handler({"body": json.dumps({"text": "Cancel my order"})}, _FakeContext())
        mock_get.assert_not_called()
        self.assertEqual(res["statusCode"], 503)
        body = json.loads(res["body"])
        self.assertEqual(body["status"], "suspended")
        self.assertEqual(body["request_id"], "req-1234")

    def test_returns_502_when_endpoint_name_missing(self) -> None:
        os.environ.pop("ENDPOINT_NAME", None)
        res = self.handler.lambda_handler({"body": json.dumps({"text": "Cancel my order"})}, _FakeContext())
        self.assertEqual(res["statusCode"], 502)
        self.assertEqual(json.loads(res["body"])["request_id"], "req-1234")

    def test_returns_400_on_validation_errors_and_non_dict_bodies(self) -> None:
        bad_events = [
            {},
            {"body": "not-json"},
            {"body": "123"},
            {"body": '"plain-string"'},
            {"body": "null"},
            {"body": "[1, 2]"},
            {"body": json.dumps(["not", "a", "dict"])},
            {"body": json.dumps({"text": 42})},
            {"body": json.dumps({"text": "   "})},
            {"body": json.dumps({"text": "!!!"})},
            {"body": json.dumps({"text": "a" * 2001})},
            {"body": "not!!base64", "isBase64Encoded": True},
        ]
        for event in bad_events:
            res = self.handler.lambda_handler(event, _FakeContext())
            self.assertEqual(res["statusCode"], 400, f"Expected 400 for {event}")

    def test_accepts_exact_2000_char_boundary(self) -> None:
        mock_client = MagicMock()
        mock_client.invoke_endpoint.return_value = {
            "Body": io.BytesIO(json.dumps([{"label": ["__label__get_refund"], "prob": [0.91]}]).encode("utf-8"))
        }
        self.handler._sagemaker_client = mock_client

        res = self.handler.lambda_handler({"body": json.dumps({"text": "a" * 2000})}, _FakeContext())
        self.assertEqual(res["statusCode"], 200)

    def test_returns_200_top3_and_supports_base64_body(self) -> None:
        mock_client = MagicMock()
        mock_client.invoke_endpoint.return_value = {
            "Body": io.BytesIO(
                json.dumps(
                    [
                        {
                            "label": ["__label__get_refund", "__label__track_refund", "__label__check_refund_policy"],
                            "prob": [0.9612345, 0.025, 0.01],
                        }
                    ]
                ).encode("utf-8")
            )
        }
        self.handler._sagemaker_client = mock_client

        raw = json.dumps({"text": "Where is my refund?<br />Need money back."}).encode("utf-8")
        event = {"body": base64.b64encode(raw).decode("ascii"), "isBase64Encoded": True}
        res = self.handler.lambda_handler(event, _FakeContext())

        self.assertEqual(res["statusCode"], 200)
        body = json.loads(res["body"])
        self.assertEqual(body["intent"], "get_refund")
        self.assertEqual(body["category"], "REFUND")
        self.assertEqual(body["raw_label"], "__label__get_refund")
        self.assertAlmostEqual(body["confidence"], 0.961234, places=6)
        self.assertEqual(len(body["top_predictions"]), 3)
        self.assertEqual(body["top_predictions"][1]["intent"], "track_refund")
        self.assertEqual(body["request_id"], "req-1234")

        call_kwargs = mock_client.invoke_endpoint.call_args.kwargs
        self.assertEqual(call_kwargs["EndpointName"], "test-inference-endpoint")
        self.assertEqual(
            json.loads(call_kwargs["Body"].decode("utf-8")),
            {"instances": ["where is my refund need money back"], "configuration": {"k": 3}},
        )

    def test_returns_200_order_and_unknown_intent_maps_to_other(self) -> None:
        mock_client = MagicMock()
        mock_client.invoke_endpoint.return_value = {
            "Body": io.BytesIO(json.dumps([{"label": ["__label__cancel_order"], "prob": [0.93]}]).encode("utf-8"))
        }
        self.handler._sagemaker_client = mock_client

        res = self.handler.lambda_handler({"body": json.dumps({"text": "Cancel my order"})}, _FakeContext())
        self.assertEqual(res["statusCode"], 200)
        body = json.loads(res["body"])
        self.assertEqual(body["intent"], "cancel_order")
        self.assertEqual(body["category"], "ORDER")

        mock_client.invoke_endpoint.return_value = {
            "Body": io.BytesIO(json.dumps([{"label": ["__label__unmapped_intent"], "prob": [0.55]}]).encode("utf-8"))
        }
        res2 = self.handler.lambda_handler({"body": json.dumps({"text": "Something unusual"})}, _FakeContext())
        self.assertEqual(res2["statusCode"], 200)
        body2 = json.loads(res2["body"])
        self.assertEqual(body2["intent"], "unmapped_intent")
        self.assertEqual(body2["category"], "OTHER")

    def test_returns_504_on_timeout(self) -> None:
        mock_client = MagicMock()
        timeout_exc = (
            ReadTimeoutError(endpoint_url="https://example.invalid")
            if _HAS_BOTOCORE
            else self.handler.ReadTimeoutError("timeout")
        )
        mock_client.invoke_endpoint.side_effect = timeout_exc
        self.handler._sagemaker_client = mock_client

        res = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res["statusCode"], 504)
        self.assertEqual(json.loads(res["body"])["request_id"], "req-1234")

    def test_returns_429_and_503_for_throttle_and_model_not_ready(self) -> None:
        mock_client = MagicMock()
        self.handler._sagemaker_client = mock_client

        mock_client.invoke_endpoint.side_effect = self._make_client_error("ThrottlingException", "Slow down")
        res_throttle = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res_throttle["statusCode"], 429)
        self.assertEqual(res_throttle["headers"].get("Retry-After"), "5")

        mock_client.invoke_endpoint.side_effect = self._make_client_error("ModelNotReadyException", "Cold start")
        res_cold = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res_cold["statusCode"], 503)
        self.assertEqual(res_cold["headers"].get("Retry-After"), "5")

    def test_returns_502_on_botocore_client_or_malformed_response(self) -> None:
        mock_client = MagicMock()
        self.handler._sagemaker_client = mock_client

        boto_exc = BotoCoreError() if _HAS_BOTOCORE else self.handler.BotoCoreError("endpoint conn error")
        mock_client.invoke_endpoint.side_effect = boto_exc
        res_boto = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res_boto["statusCode"], 502)

        mock_client.invoke_endpoint.side_effect = self._make_client_error("ModelError", "boom")
        res_client = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res_client["statusCode"], 502)

        mock_client.invoke_endpoint.side_effect = None
        mock_client.invoke_endpoint.return_value = {"Body": io.BytesIO(b"not-json")}
        res_bad = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res_bad["statusCode"], 502)

    def test_returns_500_json_on_unexpected_exception(self) -> None:
        with patch.object(self.handler, "_parse_body", side_effect=OSError("unexpected bug")):
            res = self.handler.lambda_handler({"body": json.dumps({"text": "Help"})}, _FakeContext())
        self.assertEqual(res["statusCode"], 500)
        body = json.loads(res["body"])
        self.assertEqual(body["error"], "Internal server error")
        self.assertEqual(body["request_id"], "req-1234")


if __name__ == "__main__":
    unittest.main()
