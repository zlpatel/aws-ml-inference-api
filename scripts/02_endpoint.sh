#!/usr/bin/env bash
# Deploy or remove the SageMaker inference endpoint with Serverless pre-flight,
# bounded wait timeout, versioned models, and safe rollback on failed updates.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

enable_err_trap "02_endpoint.sh"
load_env
load_state

ACTION="${1:-deploy}"
ENDPOINT_NAME="${ENDPOINT_NAME:-${PROJECT_NAME}-sentiment-endpoint}"
APP_STACK="${PROJECT_NAME}-app"

endpoint_exists() {
  aws_cmd sagemaker describe-endpoint --endpoint-name "${1}" >/dev/null 2>&1
}

endpoint_config_exists() {
  aws_cmd sagemaker describe-endpoint-config --endpoint-config-name "${1}" >/dev/null 2>&1
}

model_exists() {
  aws_cmd sagemaker describe-model --model-name "${1}" >/dev/null 2>&1
}

delete_endpoint_only() {
  if endpoint_exists "${ENDPOINT_NAME}"; then
    log_info "Deleting SageMaker endpoint '${ENDPOINT_NAME}'..."
    aws_cmd sagemaker delete-endpoint --endpoint-name "${ENDPOINT_NAME}"
    aws_cmd sagemaker wait endpoint-deleted --endpoint-name "${ENDPOINT_NAME}"
  else
    log_info "SageMaker endpoint '${ENDPOINT_NAME}' already absent."
  fi
}

delete_all_sagemaker() {
  delete_endpoint_only
  for cfg in "${ENDPOINT_CONFIG_NAME:-}" "${PROJECT_NAME}-cfg-serverless" "${PROJECT_NAME}-cfg-provisioned"; do
    if [[ -n "${cfg}" ]] && endpoint_config_exists "${cfg}"; then
      log_info "Deleting endpoint config '${cfg}'..."
      aws_cmd sagemaker delete-endpoint-config --endpoint-config-name "${cfg}"
    fi
  done
  for mdl in "${MODEL_NAME:-}" "${PROJECT_NAME}-model-serverless" "${PROJECT_NAME}-model-provisioned"; do
    if [[ -n "${mdl}" ]] && model_exists "${mdl}"; then
      log_info "Deleting model '${mdl}'..."
      aws_cmd sagemaker delete-model --model-name "${mdl}"
    fi
  done
}

create_sagemaker_model() {
  local mode="$1"
  local ts="$2"
  local prefix="${PROJECT_NAME:0:28}"
  local model_name="${prefix}-model-${mode}-${ts}"
  local role_arn image_uri
  role_arn="$(get_stack_output "${APP_STACK}" "SageMakerExecutionRoleArn")"
  image_uri="$(resolve_blazingtext_image "${AWS_REGION}")"

  local primary_container
  primary_container="{\"Image\":\"${image_uri}\",\"ModelDataUrl\":\"${MODEL_ARTIFACT_S3_URI}\"}"

  if [[ "${mode}" == "provisioned" ]]; then
    local subnets_csv train_sg_id subnet_1 subnet_2
    subnets_csv="$(get_stack_output "${APP_STACK}" "PrivateSubnetIds")"
    train_sg_id="$(get_stack_output "${APP_STACK}" "SageMakerTrainSgId")"
    IFS=',' read -r subnet_1 subnet_2 <<<"${subnets_csv}"
    aws_cmd sagemaker create-model \
      --model-name "${model_name}" \
      --primary-container "${primary_container}" \
      --execution-role-arn "${role_arn}" \
      --vpc-config "{\"Subnets\":[\"${subnet_1}\",\"${subnet_2}\"],\"SecurityGroupIds\":[\"${train_sg_id}\"]}" \
      --enable-network-isolation \
      --tags "Key=Project,Value=${PROJECT_NAME}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=aws-cli" >/dev/null
  else
    aws_cmd sagemaker create-model \
      --model-name "${model_name}" \
      --primary-container "${primary_container}" \
      --execution-role-arn "${role_arn}" \
      --tags "Key=Project,Value=${PROJECT_NAME}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=aws-cli" >/dev/null
  fi
  printf '%s\n' "${model_name}"
}

cleanup_unused_candidate() {
  local cfg_name="$1"
  local model_name="$2"
  if endpoint_config_exists "${cfg_name}"; then
    aws_cmd sagemaker delete-endpoint-config --endpoint-config-name "${cfg_name}" >/dev/null 2>&1 || true
  fi
  if model_exists "${model_name}"; then
    aws_cmd sagemaker delete-model --model-name "${model_name}" >/dev/null 2>&1 || true
  fi
}

cleanup_superseded_artifacts() {
  local prev_cfg="$1"
  local new_cfg="$2"
  local prev_model="$3"
  local new_model="$4"

  if [[ -n "${prev_cfg}" && "${prev_cfg}" != "${new_cfg}" ]] && endpoint_config_exists "${prev_cfg}"; then
    aws_cmd sagemaker delete-endpoint-config --endpoint-config-name "${prev_cfg}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${prev_model}" && "${prev_model}" != "${new_model}" ]] && model_exists "${prev_model}"; then
    aws_cmd sagemaker delete-model --model-name "${prev_model}" >/dev/null 2>&1 || true
  fi
}

deploy_mode() {
  local mode="$1"
  local ts model_name cfg_name status active_cfg reason
  local prev_model="${MODEL_NAME:-}"
  local prev_cfg=""
  local endpoint_existed="false"

  local prefix="${PROJECT_NAME:0:28}"
  ts="$(date -u +%Y%m%d%H%M%S)"
  model_name="$(create_sagemaker_model "${mode}" "${ts}")"
  cfg_name="${prefix}-cfg-${mode}-${ts}"

  if [[ "${mode}" == "serverless" ]]; then
    if ! aws_cmd sagemaker create-endpoint-config \
      --endpoint-config-name "${cfg_name}" \
      --production-variants "[{\"VariantName\":\"AllTraffic\",\"ModelName\":\"${model_name}\",\"ServerlessConfig\":{\"MemorySizeInMB\":2048,\"MaxConcurrency\":5}}]" \
      --tags "Key=Project,Value=${PROJECT_NAME}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=aws-cli" >/dev/null 2>&1; then
      log_warn "Serverless endpoint-config rejected by SageMaker for '${model_name}'."
      cleanup_unused_candidate "${cfg_name}" "${model_name}"
      return 2
    fi
  else
    aws_cmd sagemaker create-endpoint-config \
      --endpoint-config-name "${cfg_name}" \
      --production-variants "[{\"VariantName\":\"AllTraffic\",\"ModelName\":\"${model_name}\",\"InitialInstanceCount\":1,\"InstanceType\":\"ml.m5.large\"}]" \
      --tags "Key=Project,Value=${PROJECT_NAME}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=aws-cli" >/dev/null
  fi

  if endpoint_exists "${ENDPOINT_NAME}"; then
    endpoint_existed="true"
    prev_cfg="$(aws_cmd sagemaker describe-endpoint --endpoint-name "${ENDPOINT_NAME}" --query 'EndpointConfigName' --output text 2>/dev/null || true)"
    log_info "Updating existing endpoint '${ENDPOINT_NAME}' (${mode}) from '${prev_cfg:-unknown}' to '${cfg_name}'..."
    aws_cmd sagemaker update-endpoint \
      --endpoint-name "${ENDPOINT_NAME}" \
      --endpoint-config-name "${cfg_name}" >/dev/null
  else
    log_info "Creating endpoint '${ENDPOINT_NAME}' (${mode}) with config '${cfg_name}'..."
    aws_cmd sagemaker create-endpoint \
      --endpoint-name "${ENDPOINT_NAME}" \
      --endpoint-config-name "${cfg_name}" \
      --tags "Key=Project,Value=${PROJECT_NAME}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=aws-cli" >/dev/null
  fi

  local start_ts elapsed
  start_ts="$(date +%s)"
  while true; do
    status="$(aws_cmd sagemaker describe-endpoint --endpoint-name "${ENDPOINT_NAME}" --query 'EndpointStatus' --output text)"
    active_cfg="$(aws_cmd sagemaker describe-endpoint --endpoint-name "${ENDPOINT_NAME}" --query 'EndpointConfigName' --output text 2>/dev/null || true)"

    case "${status}" in
      InService)
        if [[ "${endpoint_existed}" == "true" && -n "${active_cfg}" && "${active_cfg}" != "${cfg_name}" ]]; then
          log_warn "Endpoint update rolled back to '${active_cfg}'; keeping existing live endpoint and cleaning candidate '${cfg_name}'."
          cleanup_unused_candidate "${cfg_name}" "${model_name}"
          if [[ "${mode}" == "serverless" ]]; then
            return 2
          fi
          return 1
        fi

        save_state_var "ENDPOINT_NAME" "${ENDPOINT_NAME}"
        save_state_var "ENDPOINT_CONFIG_NAME" "${cfg_name}"
        save_state_var "MODEL_NAME" "${model_name}"
        save_state_var "ACTIVE_ENDPOINT_MODE" "${mode}"
        cleanup_superseded_artifacts "${prev_cfg}" "${cfg_name}" "${prev_model}" "${model_name}"
        log_info "SageMaker endpoint '${ENDPOINT_NAME}' is InService (${mode})."
        return 0
        ;;
      Failed|OutOfService)
        reason="$(aws_cmd sagemaker describe-endpoint --endpoint-name "${ENDPOINT_NAME}" --query 'FailureReason' --output text 2>/dev/null || echo "unknown")"
        log_warn "Endpoint '${ENDPOINT_NAME}' entered ${status} (${mode}): ${reason}"
        if [[ "${endpoint_existed}" == "true" ]]; then
          if [[ -n "${prev_cfg}" && "${prev_cfg}" != "${cfg_name}" ]]; then
            log_warn "Rolling back existing endpoint '${ENDPOINT_NAME}' to previous config '${prev_cfg}'..."
            aws_cmd sagemaker update-endpoint \
              --endpoint-name "${ENDPOINT_NAME}" \
              --endpoint-config-name "${prev_cfg}" >/dev/null || true
          fi
          cleanup_unused_candidate "${cfg_name}" "${model_name}"
        else
          delete_endpoint_only
          cleanup_unused_candidate "${cfg_name}" "${model_name}"
        fi
        if [[ "${mode}" == "serverless" ]]; then
          return 2
        fi
        return 1
        ;;
      *)
        elapsed=$(( $(date +%s) - start_ts ))
        if [[ "${elapsed}" -ge "${ENDPOINT_WAIT_TIMEOUT}" ]]; then
          log_err "Timed out after ${ENDPOINT_WAIT_TIMEOUT}s waiting for endpoint '${ENDPOINT_NAME}' (last status: ${status})."
          log_err "AWS blocks deleting endpoints/configs/models while status is Creating or Updating. Wait for transition to InService/Failed, then inspect or clean up manually:"
          log_err "  aws sagemaker describe-endpoint --endpoint-name ${ENDPOINT_NAME}"
          log_err "  Candidate config=${cfg_name}, model=${model_name} (previous config=${prev_cfg:-none})"
          return 1
        fi
        if [[ "${ENDPOINT_POLL_INTERVAL}" -gt 0 ]]; then
          sleep "${ENDPOINT_POLL_INTERVAL}"
        fi
        ;;
    esac
  done
}

case "${ACTION}" in
  --delete)
    delete_endpoint_only
    exit 0
    ;;
  --delete-all)
    delete_all_sagemaker
    exit 0
    ;;
  deploy)
    if [[ -z "${MODEL_ARTIFACT_S3_URI:-}" ]]; then
      log_err "MODEL_ARTIFACT_S3_URI missing from state. Run scripts/01_train.sh first."
      exit 1
    fi
    if [[ "${ENDPOINT_MODE}" == "provisioned" ]]; then
      deploy_mode "provisioned"
      exit 0
    fi

    set +e
    deploy_mode "serverless"
    rc=$?
    set -e
    if [[ "${rc}" -eq 0 ]]; then
      exit 0
    fi
    if [[ "${rc}" -eq 2 && "${ALLOW_PROVISIONED_FALLBACK}" == "true" ]]; then
      log_warn "Serverless pre-flight failed; deploying provisioned ml.m5.large fallback (ALLOW_PROVISIONED_FALLBACK=true)..."
      deploy_mode "provisioned"
      exit 0
    fi
    if [[ "${rc}" -eq 2 ]]; then
      log_err "Serverless endpoint failed. Re-run with ENDPOINT_MODE=provisioned or ALLOW_PROVISIONED_FALLBACK=true in .env (ml.m5.large ~\$0.115/hr)."
    fi
    exit 1
    ;;
  *)
    log_err "Usage: $0 [deploy|--delete|--delete-all]"
    exit 1
    ;;
esac
