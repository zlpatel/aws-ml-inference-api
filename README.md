# AWS ML Support Ticket Triage API

Production-style, security-hardened, cost-optimized **Machine Learning Inference REST API** on AWS for multi-class **Customer Support Ticket Triage** (27 fine-grained intents mapped to 11 routing categories with top-3 confidence scores) using **Amazon SageMaker (BlazingText)**, **AWS Lambda (Private VPC + PrivateLink)**, **Amazon API Gateway (HTTP API + JWT Authorizer)**, **Amazon Cognito (OAuth2 PKCE + optional Google IdP)**, **Amazon S3**, **Amazon CloudFront (OAC)**, and **Hybrid CloudFormation + AWS CLI** automation.

## Architecture

![AWS ML Inference API Architecture](docs/images/architecture.png)

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for Well-Architected tradeoffs & sequence flows, or open [docs/diagrams/architecture.drawio](docs/diagrams/architecture.drawio) in draw.io / Lucidchart.

## Live UI Preview

![Live Sentiment Inference Prediction](docs/images/03-prediction-positive.png)

## Quickstart

### Prerequisites
- AWS CLI v2 (`aws --version`) configured with credentials for your target account
- Python 3.12+ (stdlib only for ML prep and Lambda)
- `zip` and `curl`

### 1. Configure Environment
```bash
cp .env.example .env
# Edit .env and set AWS_PROFILE / AWS_REGION (never commit .env)
```

### 2. Deploy End-to-End
```bash
./scripts/deploy.sh
```
This deploys:
1. `infra/storage.yaml` (private encrypted ML artifacts S3 bucket)
2. `infra/app.yaml` (private VPC, PrivateLink, IAM, Lambda, API Gateway HTTP API, Cognito, Web UI S3, CloudFront OAC)
3. Dataset preparation (`bitext27k` default, 26,872 support tickets across 27 intents, SHA-256 verified) + VPC-isolated SageMaker BlazingText training
4. SageMaker Serverless Inference endpoint (or opt-in `ml.m5.large` fallback)
5. Static SPA upload + CloudFront invalidation + `0600` local demo user credentials

### 3. Verify
```bash
./scripts/verify.sh
```
Validates `401` unauthenticated rejection, `200` Cognito ID-token prediction (`REFUND` / `ORDER` ticket triage), `403` direct S3 bucket denial, `200` CloudFront HTTPS delivery with security headers, and git secret/PII hygiene.

### 4. Pause Ongoing Cost vs. Full Cleanup
```bash
# Pause cost-incurring resources ($0.00/mo ongoing; API returns HTTP 503):
./scripts/teardown.sh --cost-only
./scripts/verify.sh --suspended

# Resume in ~3 minutes using saved model.tar.gz:
./scripts/deploy.sh --resume-cost-only

# Full wipe of all AWS stacks, S3 objects, and SageMaker artifacts:
./scripts/teardown.sh --all
```

## Estimated Cost

| Resource | Pricing Driver | 2-Hr Build & Test | After `--cost-only` | Left Running (Warning) |
| :--- | :--- | :---: | :---: | :---: |
| **SageMaker Training (`ml.c5.xlarge`)** | ~2 min runtime | `< $0.01` | `$0.00` | `$0.00` |
| **SageMaker Serverless Endpoint** | Pay-per-invoke + Free Tier | `< $0.01` | `$0.00` (deleted) | `$0.00` idle |
| **SageMaker Provisioned Fallback (`ml.m5.large`, opt-in only)** | `~$0.115/hr` | `~$0.23` | `$0.00` (deleted) | `~$83.00/mo` |
| **VPC Interface Endpoint (`sagemaker.runtime`, 2 AZs)** | `~$0.01/hr/AZ` | `~$0.04` | `$0.00` (deleted) | `~$14.40/mo` |
| **S3 Gateway Endpoint** | Free AWS service | `$0.00` | `$0.00` | `$0.00` |
| **Lambda / API GW / Cognito / CloudFront / S3** | Free Tier + tiny artifacts | `$0.00` | `$0.00` | `$0.00` |
| **Total** | | **`< $0.10`** (Serverless) | **`$0.00/mo`** | **`~$14.40/mo`** (Serverless) |

## Documentation & Tests
- **Configuration Note:** `ENDPOINT_WAIT_TIMEOUT` (default `900s`) and `ENDPOINT_POLL_INTERVAL` (default `15s`) in `.env` bound endpoint polling. Timeouts exit `1` without triggering automatic provisioned fallback (to avoid unexpected hourly charges) and print manual inspection/cleanup commands.
- **Architecture, Diagrams & Well-Architected Justification:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | [docs/diagrams/architecture.drawio](docs/diagrams/architecture.drawio) (AWS4 icons for draw.io / Lucidchart)
- **Live Demo, Screenshots & Troubleshooting Runbook:** [docs/WALKTHROUGH.md](docs/WALKTHROUGH.md)
- **Offline Tests:** `python3 -m unittest discover -s tests -v && bash tests/test_common.sh && bash tests/test_endpoint.sh` (Browser Web Crypto PKCE / `sessionStorage` UI flows are verified live via CloudFront and are out of scope for headless CLI CI.)
