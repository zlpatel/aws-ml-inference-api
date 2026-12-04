#!/usr/bin/env bash
# Prepare dataset, upload to private S3, and run VPC-isolated BlazingText training.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

enable_err_trap "01_train.sh"
load_env
load_state

STORAGE_STACK="${PROJECT_NAME}-storage"
APP_STACK="${PROJECT_NAME}-app"

ARTIFACTS_BUCKET="$(get_stack_output "${STORAGE_STACK}" "ArtifactsBucketName")"
SUBNETS_CSV="$(get_stack_output "${APP_STACK}" "PrivateSubnetIds")"
TRAIN_SG_ID="$(get_stack_output "${APP_STACK}" "SageMakerTrainSgId")"
SAGEMAKER_ROLE_ARN="$(get_stack_output "${APP_STACK}" "SageMakerExecutionRoleArn")"
IMAGE_URI="$(resolve_blazingtext_image "${AWS_REGION}")"

IFS=',' read -r SUBNET_1 SUBNET_2 <<<"${SUBNETS_CSV}"

log_info "Preparing dataset '${DATASET_NAME}'..."
python3 "${REPO_ROOT}/ml/prepare_dataset.py" \
  --dataset "${DATASET_NAME}" \
  --output-dir "${REPO_ROOT}/data" \
  --cache-dir "${REPO_ROOT}/data/cache"

DATA_PREFIX="datasets/${DATASET_NAME}"
log_info "Uploading training and validation splits to s3://${ARTIFACTS_BUCKET}/${DATA_PREFIX}/"
aws_cmd s3 cp "${REPO_ROOT}/data/train.txt" "s3://${ARTIFACTS_BUCKET}/${DATA_PREFIX}/train/train.txt" --only-show-errors
aws_cmd s3 cp "${REPO_ROOT}/data/validation.txt" "s3://${ARTIFACTS_BUCKET}/${DATA_PREFIX}/validation/validation.txt" --only-show-errors

JOB_NAME="${PROJECT_NAME}-bt-$(date -u +%Y%m%d%H%M%S)"
if [[ "${#JOB_NAME}" -gt 63 ]]; then
  JOB_NAME="${JOB_NAME:0:63}"
fi

log_info "Starting VPC-isolated SageMaker BlazingText training job: ${JOB_NAME}"
aws_cmd sagemaker create-training-job \
  --training-job-name "${JOB_NAME}" \
  --algorithm-specification "TrainingImage=${IMAGE_URI},TrainingInputMode=File" \
  --role-arn "${SAGEMAKER_ROLE_ARN}" \
  --hyper-parameters '{
    "mode": "supervised",
    "epochs": "10",
    "learning_rate": "0.05",
    "word_ngrams": "2",
    "vector_dim": "100",
    "min_count": "2",
    "early_stopping": "true",
    "patience": "3"
  }' \
  --input-data-config "[
    {
      \"ChannelName\": \"train\",
      \"DataSource\": {
        \"S3DataSource\": {
          \"S3DataType\": \"S3Prefix\",
          \"S3Uri\": \"s3://${ARTIFACTS_BUCKET}/${DATA_PREFIX}/train/\",
          \"S3DataDistributionType\": \"FullyReplicated\"
        }
      }
    },
    {
      \"ChannelName\": \"validation\",
      \"DataSource\": {
        \"S3DataSource\": {
          \"S3DataType\": \"S3Prefix\",
          \"S3Uri\": \"s3://${ARTIFACTS_BUCKET}/${DATA_PREFIX}/validation/\",
          \"S3DataDistributionType\": \"FullyReplicated\"
        }
      }
    }
  ]" \
  --output-data-config "{\"S3OutputPath\": \"s3://${ARTIFACTS_BUCKET}/models/\"}" \
  --resource-config '{"InstanceType":"ml.c5.xlarge","InstanceCount":1,"VolumeSizeInGB":10}' \
  --vpc-config "{\"Subnets\":[\"${SUBNET_1}\",\"${SUBNET_2}\"],\"SecurityGroupIds\":[\"${TRAIN_SG_ID}\"]}" \
  --enable-network-isolation \
  --stopping-condition '{"MaxRuntimeInSeconds":1800}' \
  --tags "Key=Project,Value=${PROJECT_NAME}" "Key=Environment,Value=${ENVIRONMENT}" "Key=ManagedBy,Value=aws-cli" >/dev/null

log_info "Waiting for training job '${JOB_NAME}' to finish..."
while true; do
  STATUS="$(aws_cmd sagemaker describe-training-job --training-job-name "${JOB_NAME}" --query 'TrainingJobStatus' --output text)"
  case "${STATUS}" in
    Completed)
      break
      ;;
    Failed|Stopped)
      REASON="$(aws_cmd sagemaker describe-training-job --training-job-name "${JOB_NAME}" --query 'FailureReason' --output text)"
      log_err "Training job '${JOB_NAME}' ended with ${STATUS}: ${REASON}"
      exit 1
      ;;
    *)
      sleep 15
      ;;
  esac
done

MODEL_ARTIFACT_S3_URI="$(aws_cmd sagemaker describe-training-job --training-job-name "${JOB_NAME}" --query 'ModelArtifacts.S3ModelArtifacts' --output text)"
VAL_ACC="$(aws_cmd sagemaker describe-training-job --training-job-name "${JOB_NAME}" --query "FinalMetricDataList[?MetricName=='validation:accuracy'].Value | [0]" --output text || true)"

save_state_var "TRAINING_JOB_NAME" "${JOB_NAME}"
save_state_var "MODEL_ARTIFACT_S3_URI" "${MODEL_ARTIFACT_S3_URI}"
log_info "Training completed. Model artifact: ${MODEL_ARTIFACT_S3_URI} (validation:accuracy=${VAL_ACC:-n/a})"
