#!/usr/bin/env bash
# Offline unit tests for scripts/lib/common.sh helpers.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

export ENV_FILE="/dev/null"
export STATE_DIR="${TMP_DIR}/.state"
export STATE_FILE="${STATE_DIR}/resources.env"

# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

assert_eq() {
  local expected="$1"
  local actual="$2"
  local msg="$3"
  if [[ "${expected}" != "${actual}" ]]; then
    printf '[FAIL] %s: expected=%q actual=%q\n' "${msg}" "${expected}" "${actual}" >&2
    exit 1
  fi
}

# 1. State schema v1 write & reload (and save_state_var must not clobber caller globals)
save_state_var "ARTIFACTS_BUCKET" "demo-ml-artifacts-1234abcd"
save_state_var "MODEL_ARTIFACT_S3_URI" "s3://demo/old.tar.gz"
MODEL_ARTIFACT_S3_URI="s3://demo/new.tar.gz"
save_state_var "TRAINING_JOB_NAME" "job-new"
assert_eq "s3://demo/new.tar.gz" "${MODEL_ARTIFACT_S3_URI}" "save_state_var preserves caller variable"
save_state_var "MODEL_ARTIFACT_S3_URI" "${MODEL_ARTIFACT_S3_URI}"
load_state
assert_eq "1" "${STATE_SCHEMA_VERSION}" "state schema version"
assert_eq "demo-ml-artifacts-1234abcd" "${ARTIFACTS_BUCKET}" "saved bucket"
assert_eq "s3://demo/new.tar.gz" "${MODEL_ARTIFACT_S3_URI}" "saved model uri"

# 2. Bad state schema version fails fast
printf 'STATE_SCHEMA_VERSION=99\n' >"${STATE_FILE}"
if (load_state 2>/dev/null); then
  printf '[FAIL] Expected load_state to fail on schema v99\n' >&2
  exit 1
fi
rm -f "${STATE_FILE}"

# 3. Cognito-safe PROJECT_NAME validation
validate_project_name "ml-inference-capstone"
for bad_name in "my-aws-app" "amazon-ml" "cognito-demo" "BadCaps" "ab" "a-very-long-project-name-over-thirty-chars"; do
  if validate_project_name "${bad_name}" 2>/dev/null; then
    printf '[FAIL] Expected validate_project_name to reject %s\n' "${bad_name}" >&2
    exit 1
  fi
done

# 4. ECR region lookup, fail-fast, and override
assert_eq "811284229777.dkr.ecr.us-east-1.amazonaws.com/blazingtext:1" "$(resolve_blazingtext_image us-east-1)" "us-east-1 ECR"
assert_eq "433757028032.dkr.ecr.us-west-2.amazonaws.com/blazingtext:1" "$(resolve_blazingtext_image us-west-2)" "us-west-2 ECR"
if (resolve_blazingtext_image "ap-south-9" 2>/dev/null); then
  printf '[FAIL] Expected resolve_blazingtext_image to fail fast on unsupported region\n' >&2
  exit 1
fi
BLAZINGTEXT_IMAGE_URI="123.dkr.ecr.eu-central-1.amazonaws.com/blazingtext:custom"
assert_eq "${BLAZINGTEXT_IMAGE_URI}" "$(resolve_blazingtext_image ap-south-9)" "BLAZINGTEXT_IMAGE_URI override"
unset BLAZINGTEXT_IMAGE_URI

# 5. write_cfn_params_json produces valid JSON list-of-Key=Value with mode 0600
PARAM_JSON="${TMP_DIR}/params.json"
touch "${PARAM_JSON}"
write_cfn_params_json "${PARAM_JSON}" "ProjectName=ml-inference-capstone" 'GoogleClientSecret=p@ss=w"ord'
python3 - "${PARAM_JSON}" <<'PY'
import json, pathlib, stat, sys
p = pathlib.Path(sys.argv[1])
mode = stat.S_IMODE(p.stat().st_mode)
assert mode == 0o600, f"Expected mode 0600, got {oct(mode)}"
data = json.loads(p.read_text(encoding="utf-8"))
assert data == ["ProjectName=ml-inference-capstone", 'GoogleClientSecret=p@ss=w"ord'], data
PY

printf '[PASS] All common.sh shell tests passed.\n'
