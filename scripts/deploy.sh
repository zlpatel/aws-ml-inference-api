#!/usr/bin/env bash
# Deploy or resume the Hybrid CloudFormation + SageMaker ML Inference stack.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

enable_err_trap "deploy.sh"
load_env
validate_project_name "${PROJECT_NAME}"

MODE="${1:-full}"
STORAGE_STACK="${PROJECT_NAME}-storage"
APP_STACK="${PROJECT_NAME}-app"
ENDPOINT_NAME="${ENDPOINT_NAME:-${PROJECT_NAME}-inference-endpoint}"

TMP_PARAMS_FILES=()
cleanup_temp_files() {
  for f in "${TMP_PARAMS_FILES[@]:-}"; do
    if [[ -n "${f}" && -e "${f}" ]]; then
      rm -rf "${f}"
    fi
  done
}
trap cleanup_temp_files EXIT

make_params_file() {
  local tmp_file
  tmp_file="$(mktemp)"
  TMP_PARAMS_FILES+=("${tmp_file}")
  write_cfn_params_json "${tmp_file}" "$@"
  printf '%s\n' "${tmp_file}"
}

deploy_app_stack() {
  local enable_network="$1"
  local artifacts_bucket="$2"
  local lambda_s3_key="$3"
  local s3_prefix_list="$4"
  local reserved_conc="$5"

  local enable_google="false"
  local google_id=""
  local google_secret=""
  if [[ -n "${GOOGLE_CLIENT_ID:-}" && -n "${GOOGLE_CLIENT_SECRET:-}" ]]; then
    enable_google="true"
    google_id="${GOOGLE_CLIENT_ID}"
    google_secret="${GOOGLE_CLIENT_SECRET}"
  fi

  local params_file
  params_file="$(make_params_file \
    "ProjectName=${PROJECT_NAME}" \
    "Environment=${ENVIRONMENT}" \
    "UniqueSuffix=${UNIQUE_SUFFIX}" \
    "ArtifactsBucketName=${artifacts_bucket}" \
    "LambdaCodeS3Key=${lambda_s3_key}" \
    "EndpointName=${ENDPOINT_NAME}" \
    "S3PrefixListId=${s3_prefix_list}" \
    "EnableInferenceNetwork=${enable_network}" \
    "LambdaReservedConcurrency=${reserved_conc}" \
    "EnableGoogleIdP=${enable_google}" \
    "GoogleClientId=${google_id}" \
    "GoogleClientSecret=${google_secret}")"

  local stack_status
  stack_status="$(aws_cmd cloudformation describe-stacks --stack-name "${APP_STACK}" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
  if [[ "${stack_status}" == "ROLLBACK_COMPLETE" ]]; then
    log_warn "Stack '${APP_STACK}' is in ROLLBACK_COMPLETE; deleting before re-deploy..."
    aws_cmd cloudformation delete-stack --stack-name "${APP_STACK}"
    aws_cmd cloudformation wait stack-delete-complete --stack-name "${APP_STACK}"
  fi

  log_info "Deploying CloudFormation stack '${APP_STACK}' (EnableInferenceNetwork=${enable_network})..."
  aws_cmd cloudformation deploy \
    --template-file "${REPO_ROOT}/infra/app.yaml" \
    --stack-name "${APP_STACK}" \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides "file://${params_file}" \
    --tags "Project=${PROJECT_NAME}" "Environment=${ENVIRONMENT}" "ManagedBy=aws-cli"
}

package_and_upload_lambda() {
  local artifacts_bucket="$1"
  local build_dir zip_tmp sha_short s3_key
  build_dir="$(mktemp -d)"
  TMP_PARAMS_FILES+=("${build_dir}")

  cp "${REPO_ROOT}/lambda/handler.py" "${build_dir}/handler.py"
  cp "${REPO_ROOT}/ml/text_norm.py" "${build_dir}/text_norm.py"

  zip_tmp="${build_dir}/lambda.zip"
  (cd "${build_dir}" && TZ=UTC zip -X -q "${zip_tmp}" handler.py text_norm.py)
  sha_short="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest()[:12])' "${zip_tmp}")"
  s3_key="lambda/lambda-${sha_short}.zip"

  log_info "Uploading Lambda package s3://${artifacts_bucket}/${s3_key}..."
  aws_cmd s3 cp "${zip_tmp}" "s3://${artifacts_bucket}/${s3_key}" --only-show-errors
  rm -rf "${build_dir}"
  printf '%s\n' "${s3_key}"
}

detect_reserved_concurrency() {
  local unreserved
  unreserved="$(aws_cmd lambda get-account-settings \
    --query 'AccountLimit.UnreservedConcurrentExecutions' \
    --output text 2>/dev/null || echo "0")"
  if [[ "${unreserved}" =~ ^[0-9]+$ ]] && [[ "${unreserved}" -ge 105 ]]; then
    printf '5\n'
  else
    log_warn "Account UnreservedConcurrentExecutionCount=${unreserved} (<105); setting LambdaReservedConcurrency=0 (relying on API GW throttling)."
    printf '0\n'
  fi
}

case "${MODE}" in
  --resume-cost-only)
    load_state
    if [[ -z "${ARTIFACTS_BUCKET:-}" || -z "${LAMBDA_CODE_S3_KEY:-}" || -z "${S3_PREFIX_LIST_ID:-}" || -z "${MODEL_ARTIFACT_S3_URI:-}" ]]; then
      log_err "Saved state incomplete in ${STATE_FILE}. Run full deploy first."
      exit 1
    fi
    deploy_app_stack "true" "${ARTIFACTS_BUCKET}" "${LAMBDA_CODE_S3_KEY}" "${S3_PREFIX_LIST_ID}" "${LAMBDA_RESERVED_CONCURRENCY:-0}"
    "${SCRIPT_DIR}/02_endpoint.sh" deploy
    log_info "Resumed inference endpoint and PrivateLink VPC endpoint."
    ;;

  full|"")
    UNIQUE_SUFFIX="$(ensure_unique_suffix)"

    STORAGE_PARAMS="$(make_params_file \
      "ProjectName=${PROJECT_NAME}" \
      "Environment=${ENVIRONMENT}" \
      "UniqueSuffix=${UNIQUE_SUFFIX}")"

    log_info "Deploying CloudFormation stack '${STORAGE_STACK}'..."
    aws_cmd cloudformation deploy \
      --template-file "${REPO_ROOT}/infra/storage.yaml" \
      --stack-name "${STORAGE_STACK}" \
      --parameter-overrides "file://${STORAGE_PARAMS}" \
      --tags "Project=${PROJECT_NAME}" "Environment=${ENVIRONMENT}" "ManagedBy=aws-cli"

    ARTIFACTS_BUCKET="$(get_stack_output "${STORAGE_STACK}" "ArtifactsBucketName")"
    save_state_var "ARTIFACTS_BUCKET" "${ARTIFACTS_BUCKET}"

    LAMBDA_CODE_S3_KEY="$(package_and_upload_lambda "${ARTIFACTS_BUCKET}")"
    save_state_var "LAMBDA_CODE_S3_KEY" "${LAMBDA_CODE_S3_KEY}"

    S3_PREFIX_LIST_ID="$(aws_cmd ec2 describe-prefix-lists \
      --filters "Name=prefix-list-name,Values=com.amazonaws.${AWS_REGION}.s3" \
      --query 'PrefixLists[0].PrefixListId' \
      --output text)"
    save_state_var "S3_PREFIX_LIST_ID" "${S3_PREFIX_LIST_ID}"

    LAMBDA_RESERVED_CONCURRENCY="$(detect_reserved_concurrency)"
    save_state_var "LAMBDA_RESERVED_CONCURRENCY" "${LAMBDA_RESERVED_CONCURRENCY}"

    deploy_app_stack "true" "${ARTIFACTS_BUCKET}" "${LAMBDA_CODE_S3_KEY}" "${S3_PREFIX_LIST_ID}" "${LAMBDA_RESERVED_CONCURRENCY}"

    VPC_ID="$(get_stack_output "${APP_STACK}" "VpcId")"
    save_state_var "VPC_ID" "${VPC_ID}"

    "${SCRIPT_DIR}/01_train.sh"
    "${SCRIPT_DIR}/02_endpoint.sh" deploy
    "${SCRIPT_DIR}/03_frontend.sh"
    log_info "Full deployment complete. Run scripts/verify.sh to verify end-to-end."
    ;;

  *)
    log_err "Usage: $0 [full|--resume-cost-only]"
    exit 1
    ;;
esac
