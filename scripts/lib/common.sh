#!/usr/bin/env bash
# Shared utilities, state management, validation, and AWS CLI wrapper.

set -euo pipefail

STATE_SCHEMA_VERSION=1
COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "${COMMON_DIR}/../.." && pwd)}"
STATE_DIR="${STATE_DIR:-${REPO_ROOT}/.state}"
STATE_FILE="${STATE_FILE:-${STATE_DIR}/resources.env}"

log_info() {
  printf '[INFO] %s\n' "$*" >&2
}

log_warn() {
  printf '[WARN] %s\n' "$*" >&2
}

log_err() {
  printf '[ERROR] %s\n' "$*" >&2
}

enable_err_trap() {
  local script_name="$1"
  trap 'log_err "Step failed in '"${script_name}"' at line ${LINENO}. Fix the issue and safely re-run the script (state is written only after confirmation)."' ERR
}

load_env() {
  local env_file="${ENV_FILE:-${REPO_ROOT}/.env}"
  if [[ -f "${env_file}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${env_file}"
    set +a
  fi

  PROJECT_NAME="${PROJECT_NAME:-ml-inference-capstone}"
  ENVIRONMENT="${ENVIRONMENT:-capstone-dev}"
  DATASET_NAME="${DATASET_NAME:-bitext27k}"
  ENDPOINT_MODE="${ENDPOINT_MODE:-serverless}"
  ALLOW_PROVISIONED_FALLBACK="${ALLOW_PROVISIONED_FALLBACK:-false}"
  ENDPOINT_WAIT_TIMEOUT="${ENDPOINT_WAIT_TIMEOUT:-900}"
  ENDPOINT_POLL_INTERVAL="${ENDPOINT_POLL_INTERVAL:-15}"
  DEMO_USER_EMAIL="${DEMO_USER_EMAIL:-demo@example.com}"

  if [[ -z "${AWS_REGION:-}" ]]; then
    if command -v aws >/dev/null 2>&1; then
      if [[ -n "${AWS_PROFILE:-}" ]]; then
        AWS_REGION="$(aws configure get region --profile "${AWS_PROFILE}" 2>/dev/null || true)"
      else
        AWS_REGION="$(aws configure get region 2>/dev/null || true)"
      fi
    fi
    AWS_REGION="${AWS_REGION:-us-east-1}"
  fi
  export AWS_REGION
}

aws_cmd() {
  local args=()
  if [[ -n "${AWS_PROFILE:-}" ]]; then
    args+=(--profile "${AWS_PROFILE}")
  fi
  args+=(--region "${AWS_REGION}")
  AWS_PAGER="" aws "${args[@]}" "$@"
}

validate_project_name() {
  local name="$1"
  # The Cognito Hosted UI domain is "${ProjectName}-auth-${UniqueSuffix}".
  # With a 30-char cap on PROJECT_NAME plus "-auth-" (6) and an 8-hex suffix (8),
  # the full domain prefix is at most 44 chars (under Cognito's 63-char limit),
  # and the 8-hex-digit suffix cannot contain "aws", "amazon", or "cognito".
  if [[ ! "${name}" =~ ^[a-z0-9][a-z0-9-]{1,28}[a-z0-9]$ ]]; then
    log_err "Invalid PROJECT_NAME '${name}': must be 3-30 lowercase alphanumeric/hyphen characters starting and ending with [a-z0-9]."
    return 1
  fi
  if [[ "${name}" == *"aws"* || "${name}" == *"amazon"* || "${name}" == *"cognito"* ]]; then
    log_err "Invalid PROJECT_NAME '${name}': Cognito forbids 'aws', 'amazon', or 'cognito' in domain prefixes."
    return 1
  fi
}

resolve_blazingtext_image() {
  local region="${1:-${AWS_REGION:-}}"
  if [[ -n "${BLAZINGTEXT_IMAGE_URI:-}" ]]; then
    printf '%s\n' "${BLAZINGTEXT_IMAGE_URI}"
    return 0
  fi

  local account_id=""
  case "${region}" in
    us-east-1) account_id="811284229777" ;;
    us-east-2) account_id="825641698319" ;;
    us-west-2) account_id="433757028032" ;;
    us-west-1) account_id="632365934929" ;;
    *)
      log_err "Unsupported region '${region}' for built-in BlazingText ECR mapping. Set BLAZINGTEXT_IMAGE_URI in .env (see AWS SageMaker Built-in Algorithms ECR docs)."
      return 1
      ;;
  esac
  printf '%s.dkr.ecr.%s.amazonaws.com/blazingtext:1\n' "${account_id}" "${region}"
}

ensure_state_file() {
  mkdir -p "${STATE_DIR}"
  chmod 0700 "${STATE_DIR}"
  if [[ ! -f "${STATE_FILE}" ]]; then
    printf 'STATE_SCHEMA_VERSION=%s\n' "${STATE_SCHEMA_VERSION}" >"${STATE_FILE}"
    chmod 0600 "${STATE_FILE}"
  fi
}

load_state() {
  if [[ ! -f "${STATE_FILE}" ]]; then
    return 0
  fi
  # shellcheck disable=SC1090
  source "${STATE_FILE}"
  if [[ "${STATE_SCHEMA_VERSION:-}" != "1" ]]; then
    log_err "Unsupported state file schema version '${STATE_SCHEMA_VERSION:-missing}' in ${STATE_FILE}. Expected 1."
    return 1
  fi
}

save_state_var() {
  local key="$1"
  local value="$2"
  ensure_state_file
  (load_state)

  local tmp_file
  tmp_file="$(mktemp "${STATE_DIR}/resources.env.XXXXXX")"
  chmod 0600 "${tmp_file}"

  python3 - "${STATE_FILE}" "${tmp_file}" "${key}" "${value}" "${STATE_SCHEMA_VERSION}" <<'PY'
import pathlib
import shlex
import sys

state_path = pathlib.Path(sys.argv[1])
tmp_path = pathlib.Path(sys.argv[2])
target_key = sys.argv[3]
target_val = sys.argv[4]
schema_ver = sys.argv[5]

entries: dict[str, str] = {}
if state_path.exists():
    for raw_line in state_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        try:
            parsed = shlex.split(v)
            entries[k] = parsed[0] if parsed else ""
        except ValueError:
            entries[k] = v

entries["STATE_SCHEMA_VERSION"] = schema_ver
entries[target_key] = target_val

lines = [f"STATE_SCHEMA_VERSION={shlex.quote(entries.pop('STATE_SCHEMA_VERSION'))}"]
for k in sorted(entries):
    lines.append(f"{k}={shlex.quote(entries[k])}")

tmp_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
  mv "${tmp_file}" "${STATE_FILE}"
  chmod 0600 "${STATE_FILE}"
}

ensure_unique_suffix() {
  load_state
  if [[ -n "${UNIQUE_SUFFIX:-}" ]]; then
    printf '%s\n' "${UNIQUE_SUFFIX}"
    return 0
  fi
  local suffix
  suffix="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
  save_state_var "UNIQUE_SUFFIX" "${suffix}"
  UNIQUE_SUFFIX="${suffix}"
  printf '%s\n' "${UNIQUE_SUFFIX}"
}

write_cfn_params_json() {
  local out_file="$1"
  shift
  chmod 0600 "${out_file}"
  python3 - "${out_file}" "$@" <<'PY'
import json
import pathlib
import sys

out_path = pathlib.Path(sys.argv[1])
pairs = sys.argv[2:]
out_path.write_text(json.dumps(pairs, indent=2) + "\n", encoding="utf-8")
PY
  chmod 0600 "${out_file}"
}

stack_exists() {
  local stack_name="$1"
  local status
  status="$(aws_cmd cloudformation describe-stacks \
    --stack-name "${stack_name}" \
    --query 'Stacks[0].StackStatus' \
    --output text 2>/dev/null || true)"
  [[ -n "${status}" && "${status}" != "None" && "${status}" != "DELETE_COMPLETE" ]]
}

get_stack_output() {
  local stack_name="$1"
  local output_key="$2"
  aws_cmd cloudformation describe-stacks \
    --stack-name "${stack_name}" \
    --query "Stacks[0].Outputs[?OutputKey=='${output_key}'].OutputValue | [0]" \
    --output text
}
