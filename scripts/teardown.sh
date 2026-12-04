#!/usr/bin/env bash
# Suspend cost-incurring resources (--cost-only) or delete the entire stack (--all).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

enable_err_trap "teardown.sh"
load_env
load_state

MODE="${1:---cost-only}"
STORAGE_STACK="${PROJECT_NAME}-storage"
APP_STACK="${PROJECT_NAME}-app"

empty_bucket_if_exists() {
  local bucket="$1"
  if [[ -n "${bucket}" ]] && aws_cmd s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1; then
    log_info "Emptying S3 bucket s3://${bucket}..."
    aws_cmd s3 rm "s3://${bucket}" --recursive --only-show-errors
  fi
}

wait_vpc_enis_detached() {
  local vpc_id="$1"
  if [[ -z "${vpc_id}" || "${vpc_id}" == "None" ]]; then
    return 0
  fi

  local attempt=0
  local max_attempts=18
  while [[ "${attempt}" -lt "${max_attempts}" ]]; do
    local count
    count="$(aws_cmd ec2 describe-network-interfaces \
      --filters "Name=vpc-id,Values=${vpc_id}" \
      --query 'length(NetworkInterfaces)' \
      --output text 2>/dev/null || echo "0")"
    if [[ "${count}" == "0" ]]; then
      return 0
    fi
    log_info "Waiting for ${count} VPC network interface(s) to detach in ${vpc_id}..."
    sleep 10
    attempt=$((attempt + 1))
  done
}

is_eni_dependency_failure() {
  local stack_name="$1"
  local reasons
  reasons="$(aws_cmd cloudformation describe-stack-events \
    --stack-name "${stack_name}" \
    --query "StackEvents[?ResourceStatus=='DELETE_FAILED'].ResourceStatusReason" \
    --output text 2>/dev/null || true)"
  [[ "${reasons}" =~ (NetworkInterface|DependencyViolation|has\ dependencies\ and\ cannot\ be\ deleted) ]]
}

delete_app_stack_with_eni_backoff() {
  local stack_name="$1"
  local vpc_id="$2"
  local backoffs=(30 60 120)
  local retry=0

  while true; do
    log_info "Deleting CloudFormation stack '${stack_name}' (attempt $((retry + 1)))..."
    aws_cmd cloudformation delete-stack --stack-name "${stack_name}"

    if aws_cmd cloudformation wait stack-delete-complete --stack-name "${stack_name}" 2>/dev/null; then
      log_info "Stack '${stack_name}' deleted."
      return 0
    fi

    if ! stack_exists "${stack_name}"; then
      return 0
    fi

    if ! is_eni_dependency_failure "${stack_name}"; then
      log_err "Stack '${stack_name}' failed to delete for a non-dependency reason. Inspect CloudFormation events."
      return 1
    fi

    if [[ "${retry}" -ge "${#backoffs[@]}" ]]; then
      log_err "Stack '${stack_name}' still blocked by ENI dependencies after ${#backoffs[@]} retries."
      return 1
    fi

    local delay="${backoffs[$retry]}"
    log_warn "DELETE_FAILED due to lingering ENI/dependency. Waiting for ENIs + ${delay}s exponential backoff before retry..."
    wait_vpc_enis_detached "${vpc_id}"
    sleep "${delay}"
    retry=$((retry + 1))
  done
}

suspend_inference_network() {
  if ! stack_exists "${APP_STACK}"; then
    log_warn "Stack '${APP_STACK}' does not exist."
    return 0
  fi

  local current_flag
  current_flag="$(get_stack_output "${APP_STACK}" "InferenceNetworkEnabled" || true)"
  if [[ "${current_flag}" == "false" ]]; then
    log_info "Inference network already suspended."
    return 0
  fi

  local params_json
  params_json="$(aws_cmd cloudformation describe-stacks \
    --stack-name "${APP_STACK}" \
    --query 'Stacks[0].Parameters[].ParameterKey' \
    --output text | python3 -c '
import json, sys
keys = sys.stdin.read().split()
params = []
for k in keys:
    if k == "EnableInferenceNetwork":
        params.append({"ParameterKey": k, "ParameterValue": "false"})
    else:
        params.append({"ParameterKey": k, "UsePreviousValue": True})
print(json.dumps(params))
')"

  local tmp_file
  tmp_file="$(mktemp)"
  chmod 0600 "${tmp_file}"
  trap 'rm -f "'"${tmp_file}"'"' RETURN
  printf '%s\n' "${params_json}" >"${tmp_file}"

  log_info "Updating '${APP_STACK}' with EnableInferenceNetwork=false (removes PrivateLink VPCE, sets ENDPOINT_SUSPENDED=true)..."
  aws_cmd cloudformation update-stack \
    --stack-name "${APP_STACK}" \
    --use-previous-template \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameters "file://${tmp_file}" >/dev/null
  aws_cmd cloudformation wait stack-update-complete --stack-name "${APP_STACK}"
}

case "${MODE}" in
  --cost-only)
    "${SCRIPT_DIR}/02_endpoint.sh" --delete
    suspend_inference_network
    log_info "Cost-only teardown complete. Ongoing cost: \$0.00/mo (API returns HTTP 503). Resume with scripts/deploy.sh --resume-cost-only."
    ;;

  --all)
    "${SCRIPT_DIR}/02_endpoint.sh" --delete-all

    local_vpc_id="${VPC_ID:-}"
    local_web_bucket="${WEB_UI_BUCKET:-}"
    local_art_bucket="${ARTIFACTS_BUCKET:-}"

    if stack_exists "${APP_STACK}"; then
      [[ -z "${local_vpc_id}" ]] && local_vpc_id="$(get_stack_output "${APP_STACK}" "VpcId" || true)"
      [[ -z "${local_web_bucket}" ]] && local_web_bucket="$(get_stack_output "${APP_STACK}" "WebUIBucketName" || true)"
    fi
    if stack_exists "${STORAGE_STACK}" && [[ -z "${local_art_bucket}" ]]; then
      local_art_bucket="$(get_stack_output "${STORAGE_STACK}" "ArtifactsBucketName" || true)"
    fi

    empty_bucket_if_exists "${local_web_bucket}"
    empty_bucket_if_exists "${local_art_bucket}"

    if stack_exists "${APP_STACK}"; then
      delete_app_stack_with_eni_backoff "${APP_STACK}" "${local_vpc_id}"
    fi

    if stack_exists "${STORAGE_STACK}"; then
      log_info "Deleting CloudFormation stack '${STORAGE_STACK}'..."
      aws_cmd cloudformation delete-stack --stack-name "${STORAGE_STACK}"
      aws_cmd cloudformation wait stack-delete-complete --stack-name "${STORAGE_STACK}"
    fi

    log_info "Running secondary tag cross-check for Project=${PROJECT_NAME}..."
    REMAINING="$(aws_cmd resourcegroupstaggingapi get-resources \
      --tag-filters "Key=Project,Values=${PROJECT_NAME}" \
      --query 'ResourceTagMappingList[].ResourceARN' \
      --output text 2>/dev/null || true)"
    if [[ -n "${REMAINING}" && "${REMAINING}" != "None" ]]; then
      log_warn "Tagged resources still visible (may be eventual-consistency cache): ${REMAINING}"
    else
      log_info "Tag audit clean: 0 tagged resources remaining."
    fi

    rm -f "${STATE_FILE}" "${STATE_DIR}/demo_credentials.env" "${REPO_ROOT}/frontend/config.js"
    log_info "Full teardown complete."
    ;;

  *)
    log_err "Usage: $0 [--cost-only|--all]"
    exit 1
    ;;
esac
