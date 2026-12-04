"""Offline static verification of CloudFormation templates (supports PyYAML CFN tags + stdlib fallback)."""

import re
import unittest
from pathlib import Path
from typing import Any

try:
    import yaml  # type: ignore[import-untyped]
except ImportError:
    yaml = None

REPO_ROOT = Path(__file__).resolve().parent.parent
STORAGE_TMPL = REPO_ROOT / "infra" / "storage.yaml"
APP_TMPL = REPO_ROOT / "infra" / "app.yaml"

CFN_INTRINSIC_TAGS = (
    "!Ref",
    "!Sub",
    "!GetAtt",
    "!If",
    "!Equals",
    "!Not",
    "!And",
    "!Or",
    "!Select",
    "!GetAZs",
    "!Join",
    "!FindInMap",
)


def _build_cfn_loader():
    assert yaml is not None

    class CfnSafeLoader(yaml.SafeLoader):
        pass

    def _construct_tag(loader: yaml.SafeLoader, tag_suffix: str, node: Any) -> dict[str, Any]:
        key = "Ref" if tag_suffix == "Ref" else f"Fn::{tag_suffix}"
        if isinstance(node, yaml.ScalarNode):
            val: Any = loader.construct_scalar(node)
        elif isinstance(node, yaml.SequenceNode):
            val = loader.construct_sequence(node, deep=True)
        else:
            val = loader.construct_mapping(node, deep=True)
        return {key: val}

    for tag in CFN_INTRINSIC_TAGS:
        suffix = tag[1:]
        CfnSafeLoader.add_constructor(
            tag, lambda loader, node, s=suffix: _construct_tag(loader, s, node)
        )
    return CfnSafeLoader


def _load_yaml(path: Path) -> dict[str, Any]:
    assert yaml is not None
    loader = _build_cfn_loader()
    return yaml.load(path.read_text(encoding="utf-8"), Loader=loader)


def _walk_values(obj: Any):
    if isinstance(obj, dict):
        for k, v in obj.items():
            yield k, v
            yield from _walk_values(v)
    elif isinstance(obj, list):
        for item in obj:
            yield from _walk_values(item)


class TestCfnTemplates(unittest.TestCase):
    def test_no_public_cidr_in_templates(self) -> None:
        for path in (STORAGE_TMPL, APP_TMPL):
            non_comment_lines = [
                line for line in path.read_text(encoding="utf-8").splitlines() if not line.lstrip().startswith("#")
            ]
            body = "\n".join(non_comment_lines)
            self.assertNotIn("0.0.0.0/0", body, f"Found 0.0.0.0/0 in {path.name}")
            self.assertNotIn("::/0", body, f"Found ::/0 in {path.name}")

    def test_project_name_allowed_pattern_blocks_reserved_words(self) -> None:
        pattern_re = re.compile(r"AllowedPattern:\s*'([^']+)'")
        for path in (STORAGE_TMPL, APP_TMPL):
            text = path.read_text(encoding="utf-8")
            match = pattern_re.search(text)
            self.assertIsNotNone(match, f"Missing ProjectName AllowedPattern in {path.name}")
            regex = re.compile(match.group(1))
            self.assertIsNotNone(regex.match("ml-inference-capstone"))
            for forbidden in ("aws-demo", "amazon-ml", "my-cognito-app", "UPPERCASE", "a"):
                self.assertIsNone(regex.match(forbidden), f"{forbidden!r} should be rejected")

    def test_enable_inference_network_controls_only_vpce_and_lambda_flag(self) -> None:
        text = APP_TMPL.read_text(encoding="utf-8")
        if yaml is not None:
            doc = _load_yaml(APP_TMPL)
            resources = doc["Resources"]
            gated = [name for name, res in resources.items() if res.get("Condition") == "CreateInferenceNetwork"]
            self.assertEqual(gated, ["SageMakerRuntimeVpcEndpoint"])

            env_vars = resources["PredictFunction"]["Properties"]["Environment"]["Variables"]
            self.assertEqual(
                env_vars["ENDPOINT_SUSPENDED"],
                {"Fn::If": ["CreateInferenceNetwork", "false", "true"]},
            )
        else:
            # Pure-stdlib structural verification when PyYAML is absent locally
            occurrences = re.findall(r"Condition:\s*CreateInferenceNetwork", text)
            self.assertEqual(len(occurrences), 1)
            self.assertIn("SageMakerRuntimeVpcEndpoint:\n    Type: AWS::EC2::VPCEndpoint\n    Condition: CreateInferenceNetwork", text)
            self.assertIn('ENDPOINT_SUSPENDED: !If [CreateInferenceNetwork, "false", "true"]', text)

    def test_all_s3_buckets_block_public_access(self) -> None:
        for path in (STORAGE_TMPL, APP_TMPL):
            if yaml is not None:
                doc = _load_yaml(path)
                buckets = [
                    (name, res)
                    for name, res in doc["Resources"].items()
                    if res.get("Type") == "AWS::S3::Bucket"
                ]
                self.assertTrue(buckets, f"Expected S3 bucket in {path.name}")
                for name, res in buckets:
                    pab = res["Properties"].get("PublicAccessBlockConfiguration", {})
                    for flag in ("BlockPublicAcls", "BlockPublicPolicy", "IgnorePublicAcls", "RestrictPublicBuckets"):
                        self.assertIs(pab.get(flag), True, f"{name} missing {flag}=true")
            else:
                text = path.read_text(encoding="utf-8")
                bucket_count = len(re.findall(r"Type:\s*AWS::S3::Bucket\b", text))
                self.assertGreaterEqual(bucket_count, 1)
                for flag in ("BlockPublicAcls: true", "BlockPublicPolicy: true", "IgnorePublicAcls: true", "RestrictPublicBuckets: true"):
                    self.assertEqual(len(re.findall(flag, text)), bucket_count)

    def test_csp_connect_src_is_present_and_acyclic(self) -> None:
        if yaml is not None:
            doc = _load_yaml(APP_TMPL)
            headers_res = doc["Resources"]["CloudFrontResponseHeadersPolicy"]
            csp = headers_res["Properties"]["ResponseHeadersPolicyConfig"]["SecurityHeadersConfig"]["ContentSecurityPolicy"]["ContentSecurityPolicy"]
            csp_str = csp["Fn::Sub"]
            self.assertIn("connect-src 'self' https://*.execute-api.${AWS::Region}.amazonaws.com https://${ProjectName}-auth-${UniqueSuffix}.auth.${AWS::Region}.amazoncognito.com", csp_str)
            # Ensure ResponseHeadersPolicy never creates a dependency cycle with HttpApi
            refs = [v for k, v in _walk_values(headers_res) if k == "Ref"]
            self.assertNotIn("HttpApi", refs)
            self.assertNotIn("HttpApi", csp_str)
        else:
            text = APP_TMPL.read_text(encoding="utf-8")
            self.assertIn("connect-src 'self' https://*.execute-api.${AWS::Region}.amazonaws.com https://${ProjectName}-auth-${UniqueSuffix}.auth.${AWS::Region}.amazoncognito.com", text)
            policy_block = text.split("CloudFrontResponseHeadersPolicy:", 1)[1].split("CloudFrontDistribution:", 1)[0]
            self.assertNotIn("HttpApi", policy_block)


if __name__ == "__main__":
    unittest.main()
