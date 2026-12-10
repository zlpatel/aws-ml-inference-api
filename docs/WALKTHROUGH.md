# Operations & Live Demo Walkthrough

## 1. Prerequisites & Local Configuration
1. Install AWS CLI v2, Python 3.12+, `zip`, and `curl`.
2. Configure your local AWS CLI profile (example: `aws configure --profile <your-profile>`).
3. Copy `.env.example` to `.env` (gitignored) and set `AWS_PROFILE` and `AWS_REGION`:
   ```bash
   cp .env.example .env
   ```
   > **Security Note:** Never commit `.env`, `.state/`, or `frontend/config.js`. Generated demo credentials are written locally to `.state/demo_credentials.env` with permissions `0600`.

### Optional: Enable Google Sign-In in Cognito Hosted UI
By default, Cognito provisions native email/password sign-in via pure AWS CLI (`EnableGoogleIdP=false`). To add **Sign in with Google**:
1. Open Google Cloud Console &rarr; **APIs & Services** &rarr; **Credentials** &rarr; **Create OAuth client ID** (Web application).
2. After running `./scripts/deploy.sh` once (or knowing your `ProjectName` + `UniqueSuffix`), add the Authorized Redirect URI:
   `https://<PROJECT_NAME>-auth-<UNIQUE_SUFFIX>.auth.<AWS_REGION>.amazoncognito.com/oauth2/idpresponse`
3. Set `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in your local `.env`.
4. Re-run `./scripts/deploy.sh` (`deploy.sh` passes the secret via a `0600` temporary `file://` parameter file, never via CLI flags).

---

## 2. Deployment & Verification

### Full Deployment
```bash
./scripts/deploy.sh
```
- Creates private encrypted S3 storage (`<project>-storage`).
- Packages `lambda/handler.py` + `ml/text_norm.py` into a content-hashed zip and deploys `<project>-app`.
- Downloads and SHA-256 verifies `bitext_support_27k.csv` (26,872 customer support tickets across 27 intents), uploads splits to S3, and runs VPC-isolated BlazingText training (`ml.c5.xlarge`, ~2 min).
- Deploys SageMaker Serverless Inference (bounded by `ENDPOINT_WAIT_TIMEOUT`, default `900s`; opt-in `ALLOW_PROVISIONED_FALLBACK=true` if needed; safe rollback on failed updates).
- Syncs the SPA to private S3, invalidates CloudFront, and writes demo credentials to `.state/demo_credentials.env`.
- *Scope note:* Automated offline CI tests Python ML/Lambda logic, CloudFormation templates, and bash scripts; browser-only PKCE (`window.crypto.subtle`) and `sessionStorage` token expiry behaviors are verified manually in the CloudFront UI.

### Automated End-to-End Verification
```bash
./scripts/verify.sh
```
Checks:
1. `POST /predict` without JWT &rarr; `HTTP 401`
2. `POST /predict` with Cognito ID token on refund & order-cancellation samples &rarr; `HTTP 200` (`REFUND` / `ORDER`)
3. Direct S3 object URL &rarr; `HTTP 403` (bucket remains private)
4. CloudFront HTTPS URL &rarr; `HTTP 200` with `Strict-Transport-Security` and `Content-Security-Policy` headers
5. Git secret & PII hygiene scan (`./scripts/verify.sh --secrets-only`)

---

## 3. Verified Live UI Screenshots

| Step | Screenshot |
| :--- | :--- |
| **Cognito Hosted UI Login (OAuth2 PKCE)** | ![Cognito Login](images/01-cognito-login.png) |
| **Authenticated CloudFront SPA** | ![Authenticated UI](images/02-authenticated-ui.png) |
| **Refund Ticket Triage (`REFUND / track_refund`, `80.6%`, `152.46 ms`)** | ![Refund Triage](images/03-triage-refund.png) |
| **Cancel Order Triage (`ORDER / cancel_order`, `71.3%`, cold start)** | ![Cancel Order Triage](images/04-triage-cancel.png) |
| **Payment Issue Triage (`PAYMENT / check_payment_methods`, `58.8%`, `35.87 ms` warm)** | ![Payment Issue Triage](images/05-triage-payment.png) |

---

## 4. Live Demo Script
1. **Show Privacy:** Open the direct S3 bucket URL from `.state/resources.env` to show `403 AccessDenied`, then open `CLOUDFRONT_URL` (`https://...`) to load the SPA cleanly over HTTPS.
2. **Authenticate:** Click **Sign In** &rarr; authenticate on Cognito Hosted UI using the email/password in `.state/demo_credentials.env` (or Google IdP if enabled). Note the OAuth2 PKCE redirect returning an ID token.
3. **Run Inference:** Click **Refund**, **Cancel Order**, and **Payment Issue** sample presets (or type custom support inquiry) &rarr; click **Classify Ticket** &rarr; expand **Raw JSON Response** to show primary category, intent, top-3 predictions, latency, and request ID.
4. **Show Auth Enforcement:** Copy the `ApiBaseUrl` and run an unauthenticated `curl -X POST <ApiBaseUrl>/predict -d '{"text":"hello"}'` to demonstrate API Gateway rejecting traffic with `401` before Lambda executes.
5. **Show Cost-Saving Pause Mode (Optional):** Run `./scripts/teardown.sh --cost-only`, submit another request in the UI, and show the instant `503 Service Paused (Cost-Saving Mode)` banner with `$0.00/mo` ongoing spend.

---

## 5. Cost Suspension & Full Cleanup
- **Pause between working sessions (`$0.00/mo` ongoing):**
  ```bash
  ./scripts/teardown.sh --cost-only
  ./scripts/verify.sh --suspended
  ```
  Deletes the SageMaker endpoint and `sagemaker.runtime` VPC Interface Endpoint while keeping `model.tar.gz`, Cognito, API Gateway, Lambda (`ENDPOINT_SUSPENDED=true`), and CloudFront intact.
- **Resume before meeting or demo (~3 min):**
  ```bash
  ./scripts/deploy.sh --resume-cost-only
  ./scripts/verify.sh
  ```
- **Complete deletion after demo:**
  ```bash
  ./scripts/teardown.sh --all
  ```
  Deletes SageMaker resources, empties both S3 buckets, deletes the CloudFormation stacks (with exponential backoff retry if Lambda VPC ENIs delay subnet deletion), and verifies `0` tagged resources remain.

---

## 6. Challenges & Troubleshooting Log (Engineering Notes)

| Challenge Encountered | Root Cause | Resolution Applied |
| :--- | :--- | :--- |
| **Serverless Endpoint + VPC Requirement** | SageMaker Serverless Inference rejects `VpcConfig` on the endpoint model. | Isolated SageMaker Training in private subnets (`VpcConfig` + S3 Gateway EP) and routed Lambda inference over a `sagemaker.runtime` PrivateLink VPC Interface Endpoint. |
| **API Gateway JWT `401` with Cognito Access Tokens** | Cognito Access Tokens carry `client_id` instead of `aud`, failing HTTP API JWT Authorizer `Audience` checks. | Standardized SPA PKCE and `verify.sh` on Cognito **ID tokens** (`aud == CognitoClientId`). |
| **Private VPC Lambda Timeout After `--cost-only`** | Deleting the endpoint & PrivateLink VPCE caused Lambda calls to hang for 30s (`502`/`504`). | Added `ENDPOINT_SUSPENDED` env flag driven by CloudFormation `EnableInferenceNetwork` to return instant HTTP `503` in `<50ms`. |
| **Train / Serve Tokenization Skew** | Preprocessing differences between training and Lambda inference degrade accuracy. | Extracted HTML stripping (`<br />`) and normalization into shared `ml/text_norm.py` packaged directly into the Lambda zip. |
| **VPC Lambda ENI Teardown Delay** | Hyperplane ENIs linger briefly after Lambda deletion, triggering `DELETE_FAILED` on subnets/SGs. | `teardown.sh --all` polls VPC ENIs and retries `delete-stack` with exponential backoff (`30s -> 60s -> 120s`) on ENI dependency errors. |
| **SageMaker Training `ResourceLimitExceeded`** | New/personal AWS accounts default to `0` instances for SageMaker Training Jobs (`ml.c5.xlarge` quota `L-E2BB44FE = 0`). | Requested quota increase (`L-E2BB44FE` &rarr; `1`) via `aws service-quotas request-service-quota-increase` and paused VPCE via `--cost-only` (`$0.00/mo`) while awaiting AWS approval. |
| **Lambda Account Concurrency Quota = 10** | New AWS accounts have `UnreservedConcurrentExecutions = 10` (below AWS's 100-minimum threshold for reserving concurrency). | `deploy.sh` queries `lambda get-account-settings` and automatically falls back to `LambdaReservedConcurrency=0`, relying on API Gateway route throttling (`10 rps / 20 burst`). |
