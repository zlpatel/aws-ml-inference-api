#!/usr/bin/env bash
# End-to-end verification and git repository secret/PII hygiene checks.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

enable_err_trap "verify.sh"
load_env

MODE="${1:-full}"

run_secret_hygiene_scan() {
  log_info "Running git repository secret & PII hygiene scan..."
  local tracked_files
  tracked_files="$(git -C "${REPO_ROOT}" ls-files)"
  if [[ -z "${tracked_files}" ]]; then
    log_err "No tracked files found in git index."
    return 1
  fi

  python3 - "${REPO_ROOT}" "${AWS_PROFILE:-}" <<'PY'
import pathlib
import re
import subprocess
import sys

repo_root = pathlib.Path(sys.argv[1])
local_profile = sys.argv[2].strip()

tracked = subprocess.check_output(
    ["git", "-C", str(repo_root), "ls-files"], text=True
).splitlines()

# Public AWS 1P BlazingText ECR account IDs are non-sensitive regional constants.
ALLOWED_PUBLIC_ACCOUNT_IDS = {
    "811284229777",
    "825641698319",
    "433757028032",
    "632365934929",
}

forbidden_files = {".env", ".state/resources.env", ".state/demo_credentials.env", "frontend/config.js", "docs/IMPLEMENTATION_PLAN.md"}
errors: list[str] = []

akia_re = re.compile(r"AKIA[0-9A-Z]{16}")
acct_re = re.compile(r"(?<![0-9A-Za-z])([0-9]{12})(?![0-9A-Za-z])")
priv_key_re = re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----")

for rel in tracked:
    if rel in forbidden_files or rel.endswith((".pem", ".key", ".zip")):
        errors.append(f"Forbidden file tracked in git: {rel}")
        continue

    full_path = repo_root / rel
    if not full_path.is_file():
        continue
    text = full_path.read_text(encoding="utf-8", errors="ignore")

    if akia_re.search(text):
        errors.append(f"AWS Access Key pattern found in {rel}")
    if priv_key_re.search(text):
        errors.append(f"Private key block found in {rel}")
    for acct in acct_re.findall(text):
        if acct not in ALLOWED_PUBLIC_ACCOUNT_IDS:
            errors.append(f"Unexpected 12-digit numeric ID ({acct}) in {rel}")
    if local_profile and re.search(rf"\b{re.escape(local_profile)}\b", text):
        errors.append(f"Local AWS_PROFILE value leaked in tracked file {rel}")

if errors:
    for err in errors:
        print(f"[ERROR] {err}", file=sys.stderr)
    sys.exit(1)

print(f"[INFO] Hygiene scan passed ({len(tracked)} tracked files checked).")
PY
}

assert_http_code() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "${actual}" != "${expected}" ]]; then
    log_err "${label}: expected HTTP ${expected}, got ${actual}"
    exit 1
  fi
  log_info "PASS ${label}: HTTP ${actual}"
}

run_aws_e2e_checks() {
  local check_mode="$1"
  load_state
  local app_stack="${PROJECT_NAME}-app"
  local api_url cf_url web_bucket client_id creds_file id_token

  api_url="$(get_stack_output "${app_stack}" "ApiBaseUrl")"
  cf_url="$(get_stack_output "${app_stack}" "CloudFrontUrl")"
  web_bucket="$(get_stack_output "${app_stack}" "WebUIBucketName")"
  client_id="$(get_stack_output "${app_stack}" "CognitoClientId")"

  # 1. Unauthenticated POST /predict -> 401
  local code_unauth
  code_unauth="$(curl -s -o /dev/null -w '%{http_code}' -X POST "${api_url}/predict" \
    -H 'Content-Type: application/json' \
    -d '{"text":"Great craftsmanship overall"}')"
  assert_http_code "401" "${code_unauth}" "Unauthenticated POST /predict"

  # 2. Authenticate demo user & extract Cognito ID token (carries `aud`)
  creds_file="${STATE_DIR}/demo_credentials.env"
  if [[ ! -f "${creds_file}" ]]; then
    log_err "Missing ${creds_file}. Run scripts/03_frontend.sh first."
    exit 1
  fi
  # shellcheck disable=SC1090
  source "${creds_file}"

  id_token="$(aws_cmd cognito-idp initiate-auth \
    --client-id "${client_id}" \
    --auth-flow USER_PASSWORD_AUTH \
    --auth-parameters "USERNAME=${DEMO_USER_EMAIL},PASSWORD=${DEMO_USER_PASSWORD}" \
    --query 'AuthenticationResult.IdToken' \
    --output text)"

  local resp_file
  resp_file="$(mktemp)"
  trap 'rm -f "'"${resp_file}"'"' RETURN

  if [[ "${check_mode}" == "suspended" ]]; then
    local code_susp
    code_susp="$(curl -s -o "${resp_file}" -w '%{http_code}' -X POST "${api_url}/predict" \
      -H 'Content-Type: application/json' \
      -H "Authorization: Bearer ${id_token}" \
      -d '{"text":"Wonderful experience"}')"
    assert_http_code "503" "${code_susp}" "Suspended POST /predict"
    python3 - "${resp_file}" <<'PY'
import json, pathlib, sys
body = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert body.get("status") == "suspended", f"Unexpected 503 payload: {body}"
print("[INFO] PASS 503 payload status=suspended")
PY
  else
    # 2a. Refund ticket sample
    local code_refund
    code_refund="$(curl -s -o "${resp_file}" -w '%{http_code}' -X POST "${api_url}/predict" \
      -H 'Content-Type: application/json' \
      -H "Authorization: Bearer ${id_token}" \
      -d '{"text":"I returned my package last week and still need a refund, how do I get my money back?"}')"
    assert_http_code "200" "${code_refund}" "Authenticated refund POST /predict"
    python3 - "${resp_file}" "REFUND" <<'PY'
import json, pathlib, sys
body = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
expected = sys.argv[2]
assert body.get("category") == expected, f"Expected category {expected}, got {body}"
assert isinstance(body.get("intent"), str) and body["intent"], f"Missing intent: {body}"
assert isinstance(body.get("top_predictions"), list) and len(body["top_predictions"]) >= 1, f"Missing top_predictions: {body}"
conf = float(body.get("confidence", -1))
assert 0.0 <= conf <= 1.0, f"Invalid confidence: {conf}"
print(f"[INFO] PASS Prediction={body['category']}/{body['intent']} confidence={conf}")
PY

    # 2b. Cancel order ticket sample
    local code_order
    code_order="$(curl -s -o "${resp_file}" -w '%{http_code}' -X POST "${api_url}/predict" \
      -H 'Content-Type: application/json' \
      -H "Authorization: Bearer ${id_token}" \
      -d '{"text":"I need assistance canceling my recent order"}')"
    assert_http_code "200" "${code_order}" "Authenticated order POST /predict"
    python3 - "${resp_file}" "ORDER" <<'PY'
import json, pathlib, sys
body = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
expected = sys.argv[2]
assert body.get("category") == expected, f"Expected category {expected}, got {body}"
assert isinstance(body.get("intent"), str) and body["intent"], f"Missing intent: {body}"
assert isinstance(body.get("top_predictions"), list) and len(body["top_predictions"]) >= 1, f"Missing top_predictions: {body}"
conf = float(body.get("confidence", -1))
assert 0.0 <= conf <= 1.0, f"Invalid confidence: {conf}"
print(f"[INFO] PASS Prediction={body['category']}/{body['intent']} confidence={conf}")
PY
  fi

  # 3. Direct S3 bucket access must be blocked (403)
  local code_s3
  code_s3="$(curl -s -o /dev/null -w '%{http_code}' "https://${web_bucket}.s3.${AWS_REGION}.amazonaws.com/index.html")"
  assert_http_code "403" "${code_s3}" "Direct S3 access blocked"

  # 4. CloudFront HTTPS OAC delivery + security headers check
  local hdr_file code_cf
  hdr_file="$(mktemp)"
  code_cf="$(curl -s -D "${hdr_file}" -o /dev/null -w '%{http_code}' "${cf_url}/index.html")"
  assert_http_code "200" "${code_cf}" "CloudFront OAC HTTPS UI"
  grep -qi '^strict-transport-security:' "${hdr_file}" || { log_err "Missing HSTS header"; rm -f "${hdr_file}"; exit 1; }
  grep -qi '^content-security-policy:' "${hdr_file}" || { log_err "Missing CSP header"; rm -f "${hdr_file}"; exit 1; }
  rm -f "${hdr_file}"
  log_info "PASS CloudFront security headers verified."
}

case "${MODE}" in
  --secrets-only)
    run_secret_hygiene_scan
    ;;
  --suspended)
    run_secret_hygiene_scan
    run_aws_e2e_checks "suspended"
    ;;
  full|"")
    run_secret_hygiene_scan
    run_aws_e2e_checks "active"
    ;;
  *)
    log_err "Usage: $0 [full|--suspended|--secrets-only]"
    exit 1
    ;;
esac
