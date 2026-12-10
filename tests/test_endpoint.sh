#!/usr/bin/env bash
# Offline stubbed-AWS tests for scripts/02_endpoint.sh (timeout, rollback, serverless fallback).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

mkdir -p "${TMP_DIR}/bin"

cat >"${TMP_DIR}/bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

STUB_DIR="${TEST_STUB_DIR}"
printf '%s\n' "$*" >>"${STUB_DIR}/aws_calls.log"

# Strip leading --profile / --region flags
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile|--region) shift 2 ;;
    *) break ;;
  esac
done

svc="${1:-}"
op="${2:-}"
shift 2 || true

if [[ "${svc}" == "cloudformation" && "${op}" == "describe-stacks" ]]; then
  query=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --query) query="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  case "${query}" in
    *SageMakerExecutionRoleArn*) printf 'arn:aws:iam::stub-acct:role/stub-sm-role\n' ;;
    *PrivateSubnetIds*) printf 'subnet-111,subnet-222\n' ;;
    *SageMakerTrainSgId*) printf 'sg-333\n' ;;
    *) printf 'stub-output\n' ;;
  esac
  exit 0
fi

if [[ "${svc}" != "sagemaker" ]]; then
  exit 0
fi

case "${op}" in
  create-model)
    name=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --model-name) name="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "${name}" >>"${STUB_DIR}/models.txt"
    ;;
  describe-model)
    name=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --model-name) name="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    grep -Fxq "${name}" "${STUB_DIR}/models.txt" 2>/dev/null
    ;;
  delete-model)
    name=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --model-name) name="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ -f "${STUB_DIR}/models.txt" ]]; then
      grep -Fxv "${name}" "${STUB_DIR}/models.txt" >"${STUB_DIR}/models.tmp" || true
      mv "${STUB_DIR}/models.tmp" "${STUB_DIR}/models.txt"
    fi
    ;;
  create-endpoint-config)
    name=""
    variants=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --endpoint-config-name) name="$2"; shift 2 ;;
        --production-variants) variants="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ -f "${STUB_DIR}/reject_serverless" && "${variants}" == *"ServerlessConfig"* ]]; then
      exit 1
    fi
    printf '%s\n' "${name}" >>"${STUB_DIR}/cfgs.txt"
    ;;
  describe-endpoint-config)
    name=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --endpoint-config-name) name="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    grep -Fxq "${name}" "${STUB_DIR}/cfgs.txt" 2>/dev/null
    ;;
  delete-endpoint-config)
    name=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --endpoint-config-name) name="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ -f "${STUB_DIR}/cfgs.txt" ]]; then
      grep -Fxv "${name}" "${STUB_DIR}/cfgs.txt" >"${STUB_DIR}/cfgs.tmp" || true
      mv "${STUB_DIR}/cfgs.tmp" "${STUB_DIR}/cfgs.txt"
    fi
    ;;
  describe-endpoint)
    query=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --query) query="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ ! -f "${STUB_DIR}/ep_exists" ]]; then
      exit 255
    fi
    case "${query}" in
      EndpointStatus) cat "${STUB_DIR}/ep_status" ;;
      EndpointConfigName) cat "${STUB_DIR}/ep_cfg" ;;
      FailureReason) printf 'Container failed serverless health check\n' ;;
      *) printf 'InService\n' ;;
    esac
    ;;
  create-endpoint)
    cfg=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --endpoint-config-name) cfg="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    touch "${STUB_DIR}/ep_exists"
    printf '%s\n' "${cfg}" >"${STUB_DIR}/ep_cfg"
    if [[ -f "${STUB_DIR}/next_status" ]]; then
      cp "${STUB_DIR}/next_status" "${STUB_DIR}/ep_status"
    else
      printf 'InService\n' >"${STUB_DIR}/ep_status"
    fi
    ;;
  update-endpoint)
    cfg=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --endpoint-config-name) cfg="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "${cfg}" >"${STUB_DIR}/ep_cfg"
    if [[ -f "${STUB_DIR}/update_next_status" ]]; then
      cp "${STUB_DIR}/update_next_status" "${STUB_DIR}/ep_status"
      rm -f "${STUB_DIR}/update_next_status"
    else
      printf 'InService\n' >"${STUB_DIR}/ep_status"
    fi
    ;;
  delete-endpoint)
    rm -f "${STUB_DIR}/ep_exists" "${STUB_DIR}/ep_status" "${STUB_DIR}/ep_cfg"
    ;;
  wait)
    exit 0
    ;;
esac
STUB
chmod +x "${TMP_DIR}/bin/aws"

export PATH="${TMP_DIR}/bin:${PATH}"

setup_case() {
  local case_dir="$1"
  rm -rf "${case_dir}"
  mkdir -p "${case_dir}/.state"
  export TEST_STUB_DIR="${case_dir}"
  export ENV_FILE="/dev/null"
  export STATE_DIR="${case_dir}/.state"
  export STATE_FILE="${STATE_DIR}/resources.env"
  export PROJECT_NAME="ml-cap-test"
  export ENVIRONMENT="test"
  export AWS_REGION="us-east-1"
  export ENDPOINT_POLL_INTERVAL=0
  export ENDPOINT_WAIT_TIMEOUT=1
  export ENDPOINT_MODE="serverless"
  export ALLOW_PROVISIONED_FALLBACK="false"

  cat >"${STATE_FILE}" <<'ENV'
STATE_SCHEMA_VERSION=1
MODEL_ARTIFACT_S3_URI='s3://stub-bucket/model.tar.gz'
ENV
}

# 1. Timeout when endpoint stays Creating beyond ENDPOINT_WAIT_TIMEOUT
CASE1="${TMP_DIR}/case1"
setup_case "${CASE1}"
printf 'Creating\n' >"${CASE1}/next_status"
if "${REPO_ROOT}/scripts/02_endpoint.sh" deploy >"${CASE1}/out.log" 2>&1; then
  printf '[FAIL] Expected timeout failure in case1\n' >&2
  exit 1
fi
grep -q "Timed out after 1s" "${CASE1}/out.log"
if grep -q "sagemaker delete-endpoint " "${CASE1}/aws_calls.log"; then
  printf '[FAIL] Timeout should not delete endpoint prematurely\n' >&2
  exit 1
fi

# 2. Failed update on existing live endpoint: NO delete-endpoint, YES rollback to old-cfg, old model intact
CASE2="${TMP_DIR}/case2"
setup_case "${CASE2}"
export ENDPOINT_WAIT_TIMEOUT=10
touch "${CASE2}/ep_exists"
printf 'InService\n' >"${CASE2}/ep_status"
printf 'old-cfg\n' >"${CASE2}/ep_cfg"
printf 'old-cfg\n' >"${CASE2}/cfgs.txt"
printf 'old-model\n' >"${CASE2}/models.txt"
printf 'Failed\n' >"${CASE2}/update_next_status"
cat >>"${STATE_FILE}" <<'ENV'
ENDPOINT_NAME='ml-cap-test-inference-endpoint'
ENDPOINT_CONFIG_NAME='old-cfg'
MODEL_NAME='old-model'
ENV

if "${REPO_ROOT}/scripts/02_endpoint.sh" deploy >"${CASE2}/out.log" 2>&1; then
  printf '[FAIL] Expected failed update exit non-zero in case2\n' >&2
  exit 1
fi
if grep -q "sagemaker delete-endpoint " "${CASE2}/aws_calls.log"; then
  printf '[FAIL] Failed update must NOT delete existing live endpoint\n' >&2
  cat "${CASE2}/aws_calls.log" >&2
  exit 1
fi
grep -q -- "sagemaker update-endpoint --endpoint-name ml-cap-test-inference-endpoint --endpoint-config-name old-cfg" "${CASE2}/aws_calls.log"
if grep -q -- "delete-model --model-name old-model" "${CASE2}/aws_calls.log"; then
  printf '[FAIL] Previous live model must NOT be deleted when update fails\n' >&2
  exit 1
fi

# 3. Serverless rejection (rc=2): fails when ALLOW_PROVISIONED_FALLBACK=false, succeeds when true
CASE3="${TMP_DIR}/case3"
setup_case "${CASE3}"
export ENDPOINT_WAIT_TIMEOUT=10
touch "${CASE3}/reject_serverless"
if "${REPO_ROOT}/scripts/02_endpoint.sh" deploy >"${CASE3}/out_no_fb.log" 2>&1; then
  printf '[FAIL] Expected failure when ALLOW_PROVISIONED_FALLBACK=false\n' >&2
  exit 1
fi

export ALLOW_PROVISIONED_FALLBACK="true"
"${REPO_ROOT}/scripts/02_endpoint.sh" deploy >"${CASE3}/out_fb.log" 2>&1
grep -q "ACTIVE_ENDPOINT_MODE=provisioned" "${STATE_FILE}"

printf '[PASS] All 02_endpoint.sh lifecycle tests passed.\n'
