#!/usr/bin/env bash
# Generate frontend/config.js, upload static SPA to private S3, invalidate CloudFront, and provision demo user.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

enable_err_trap "03_frontend.sh"
load_env
load_state

APP_STACK="${PROJECT_NAME}-app"
WEB_BUCKET="$(get_stack_output "${APP_STACK}" "WebUIBucketName")"
CF_DIST_ID="$(get_stack_output "${APP_STACK}" "CloudFrontDistributionId")"
CF_URL="$(get_stack_output "${APP_STACK}" "CloudFrontUrl")"
USER_POOL_ID="$(get_stack_output "${APP_STACK}" "CognitoUserPoolId")"
CLIENT_ID="$(get_stack_output "${APP_STACK}" "CognitoClientId")"
COGNITO_DOMAIN_URL="$(get_stack_output "${APP_STACK}" "CognitoDomainUrl")"
API_BASE_URL="$(get_stack_output "${APP_STACK}" "ApiBaseUrl")"

log_info "Generating gitignored frontend/config.js..."
python3 - "${REPO_ROOT}/frontend/config.js" "${API_BASE_URL}" "${COGNITO_DOMAIN_URL}" "${CLIENT_ID}" "${CF_URL}/" <<'PY'
import json
import pathlib
import sys

out_path = pathlib.Path(sys.argv[1])
payload = {
    "apiBaseUrl": sys.argv[2],
    "cognitoDomainUrl": sys.argv[3],
    "cognitoClientId": sys.argv[4],
    "redirectUri": sys.argv[5],
}
out_path.write_text("window.APP_CONFIG = " + json.dumps(payload, indent=2) + ";\n", encoding="utf-8")
PY

log_info "Syncing static SPA to private S3 bucket s3://${WEB_BUCKET}/..."
aws_cmd s3 sync "${REPO_ROOT}/frontend/" "s3://${WEB_BUCKET}/" \
  --delete \
  --exclude "config.example.js" \
  --only-show-errors

log_info "Creating CloudFront invalidation on ${CF_DIST_ID}..."
aws_cmd cloudfront create-invalidation \
  --distribution-id "${CF_DIST_ID}" \
  --paths "/*" >/dev/null

CREDS_FILE="${STATE_DIR}/demo_credentials.env"
ensure_state_file
if [[ -f "${CREDS_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${CREDS_FILE}"
fi

if [[ -z "${DEMO_USER_PASSWORD:-}" ]]; then
  DEMO_USER_PASSWORD="$(python3 -c 'import secrets, string; chars = string.ascii_letters + string.digits + "!@#$%^&*"; print("A1a!" + "".join(secrets.choice(chars) for _ in range(16)))')"
fi

if ! aws_cmd cognito-idp admin-get-user --user-pool-id "${USER_POOL_ID}" --username "${DEMO_USER_EMAIL}" >/dev/null 2>&1; then
  log_info "Creating Cognito demo user '${DEMO_USER_EMAIL}'..."
  aws_cmd cognito-idp admin-create-user \
    --user-pool-id "${USER_POOL_ID}" \
    --username "${DEMO_USER_EMAIL}" \
    --user-attributes "Name=email,Value=${DEMO_USER_EMAIL}" "Name=email_verified,Value=true" \
    --message-action SUPPRESS >/dev/null
fi

aws_cmd cognito-idp admin-set-user-password \
  --user-pool-id "${USER_POOL_ID}" \
  --username "${DEMO_USER_EMAIL}" \
  --password "${DEMO_USER_PASSWORD}" \
  --permanent >/dev/null

python3 - "${CREDS_FILE}" "${DEMO_USER_EMAIL}" "${DEMO_USER_PASSWORD}" <<'PY'
import os
import pathlib
import shlex
import sys

creds_path = pathlib.Path(sys.argv[1])
email = sys.argv[2]
password = sys.argv[3]
creds_path.write_text(
    f"DEMO_USER_EMAIL={shlex.quote(email)}\nDEMO_USER_PASSWORD={shlex.quote(password)}\n",
    encoding="utf-8",
)
os.chmod(creds_path, 0o600)
PY

save_state_var "CLOUDFRONT_URL" "${CF_URL}"
save_state_var "API_BASE_URL" "${API_BASE_URL}"
save_state_var "WEB_UI_BUCKET" "${WEB_BUCKET}"
save_state_var "COGNITO_USER_POOL_ID" "${USER_POOL_ID}"
save_state_var "COGNITO_CLIENT_ID" "${CLIENT_ID}"
log_info "Frontend deployed at ${CF_URL}. Demo credentials saved privately to ${CREDS_FILE} (mode 0600)."
