# Architecture & Design Justification

## 1. System Architecture

![AWS ML Inference API Architecture](images/architecture.png)

> **Editable AWS4 Source:** [diagrams/architecture.drawio](diagrams/architecture.drawio) uses official AWS Architecture Icons (`mxgraph.aws4.*`). Open directly in **draw.io** (diagrams.net) or import into **Lucidchart** (*File &rarr; Import Diagram &rarr; draw.io*).

<details>
<summary>Mermaid text view</summary>

```mermaid
flowchart LR
    subgraph Client["Client & Edge"]
        Browser["User Browser (Static SPA)"]
        CF["Amazon CloudFront (OAC, HTTPS, HSTS/CSP)"]
        Cognito["Amazon Cognito Hosted UI (PKCE + Optional Google IdP)"]
    end

    subgraph S3Private["Private Amazon S3 (AES256, HTTPS-Only)"]
        S3Web["Static Web UI Bucket"]
        S3Art["ML Artifacts Bucket (bitext27k / model.tar.gz / lambda.zip)"]
    end

    subgraph VPC["Private VPC 10.20.0.0/16 (Zero NAT GW, Zero IGW)"]
        subgraph Subnets["2-AZ Private Subnets: 10.20.1.0/24 & 10.20.2.0/24"]
            Lambda["AWS Lambda: PredictFunction (sg-lambda -> 443)"]
            VPCE["PrivateLink VPCE: sagemaker.runtime (sg-vpce <- 443)"]
            SMTrain["SageMaker Training: BlazingText ml.c5.xlarge (sg-sagemaker-train, NetworkIsolation)"]
        end
        S3GW["S3 Gateway Endpoint ($0, PrivateRouteTable)"]
    end

    subgraph IAMLogs["IAM & Observability"]
        RoleLambda["IAM: LambdaInferenceRole (InvokeEndpoint + Own Logs + ENI)"]
        RoleSM["IAM: SageMakerExecutionRole (Scoped S3 + BlazingText ECR + ENI)"]
        CWLogs["CloudWatch Logs: /aws/lambda/* (Service-Plane Stdout, 7d)"]
    end

    APIGW["API Gateway HTTP API (ID-Token JWT Authorizer, POST /predict, 10rps)"]
    SMEndpoint["SageMaker Serverless Endpoint (BlazingText, 2048MB, $0 Idle)"]

    Browser -->|"GET / (HTTPS)"| CF
    CF -->|"OAC SigV4"| S3Web
    Browser <-->|"OAuth2 PKCE -> ID Token"| Cognito
    Browser -->|"POST /predict + Bearer ID Token"| APIGW
    APIGW -->|"Verify JWT (iss, aud, exp)"| Cognito
    APIGW -->|"Invoke"| Lambda
    Lambda -->|"HTTPS 443"| VPCE
    VPCE -->|"AWS Backbone"| SMEndpoint

    S3Art -->|"S3 Gateway EP"| S3GW
    S3GW -->|"Train Input / Model Output"| SMTrain
    S3Art -.->|"Deploy model.tar.gz"| SMEndpoint

    RoleLambda -.->|"Least Privilege"| Lambda
    RoleSM -.->|"Least Privilege"| SMTrain
    Lambda -.->|"Stdout Logs"| CWLogs
```

</details>

## 2. End-to-End Inference Sequence

```mermaid
sequenceDiagram
    actor User
    participant Browser as Static SPA (CloudFront)
    participant Cognito as Cognito Hosted UI
    participant APIGW as API Gateway (HTTP API)
    participant Lambda as Lambda (Private VPC)
    participant VPCE as PrivateLink (sagemaker.runtime)
    participant SM as SageMaker Serverless

    User->>Browser: Open CloudFront HTTPS URL
    User->>Cognito: Sign in (Email/Pass or Google IdP via PKCE)
    Cognito-->>Browser: Authorization Code -> Exchange for ID Token (JWT)
    User->>Browser: Submit text payload
    Browser->>APIGW: POST /predict (Authorization: Bearer <ID_TOKEN>)
    APIGW->>APIGW: Validate JWT iss, aud (ClientId), exp
    alt Invalid or missing JWT
        APIGW-->>Browser: 401 Unauthorized
    else Endpoint suspended (--cost-only)
        APIGW->>Lambda: Invoke handler
        Lambda-->>APIGW: 503 Service Unavailable (ENDPOINT_SUSPENDED=true)
        APIGW-->>Browser: 503 Paused banner
    else Valid JWT and active endpoint
        APIGW->>Lambda: Invoke handler (30s Lambda timeout)
        Lambda->>Lambda: Validate (1..2000 chars) & normalize via text_norm.py
        alt Invalid JSON, empty, or >2000 chars
            Lambda-->>APIGW: 400 Bad Request + request_id
            APIGW-->>Browser: 400 Validation error
        else Valid input
            Lambda->>VPCE: InvokeEndpoint({"instances": [clean_text], "configuration": {"k": 3}})
            VPCE->>SM: Forward over AWS PrivateLink
            alt ThrottlingException or ModelNotReadyException
                SM-->>Lambda: Transient SageMaker error
                Lambda-->>APIGW: 429 or 503 + Retry-After + request_id
                APIGW-->>Browser: Retryable status banner
            else ReadTimeoutError or ConnectTimeoutError
                VPCE-->>Lambda: Timeout after 20s read / 5s connect
                Lambda-->>APIGW: 504 Gateway Timeout + request_id
                APIGW-->>Browser: Timeout message
            else Upstream ClientError / BotoCoreError / bad payload
                VPCE-->>Lambda: Upstream error
                Lambda-->>APIGW: 502 Bad Gateway + request_id
                APIGW-->>Browser: Upstream error message
            else Inference succeeded
                SM-->>VPCE: [{"label": ["__label__get_refund", ...], "prob": [0.97, ...]}]
                VPCE-->>Lambda: Top-3 prediction payload
                Lambda-->>APIGW: 200 OK {"intent": "get_refund", "category": "REFUND", "top_predictions": [...]}
                APIGW-->>Browser: Render triage card & top-3 predictions
            end
        end
    end
```

> **Timeout Budget:** API Gateway HTTP API (`30s` max integration) &rarr; Lambda (`30s` function timeout) &rarr; `sagemaker-runtime` client (`5s` connect, `20s` read, `max_attempts=2` standard retries).

## 3. Service Justification ("We used X because...")

| Service | Problem Solved | Why Chosen Over Alternatives |
| :--- | :--- | :--- |
| **Amazon SageMaker (BlazingText + Serverless)** | Trains and serves a 27-intent support ticket classifier with zero custom Dockerfiles. | Built-in CPU algorithm trains `26,872` utterances in ~2 min (`< $0.01`); Serverless Inference scales to zero (`$0` idle) vs paying `~$0.115/hr` 24/7 for `ml.m5.large`. |
| **AWS PrivateLink + S3 Gateway Endpoint** | Keeps training data, model artifacts, and inference calls off the public internet without a NAT Gateway. | NAT Gateways cost `~$32/mo` per AZ; S3 Gateway Endpoint is `$0`, and `sagemaker.runtime` PrivateLink can be toggled off via `--cost-only`. |
| **AWS Lambda (Private VPC)** | Validates payloads, shares `ml/text_norm.py` with training (zero train/serve skew), and enforces `503` pause mode. | Decouples API contract from SageMaker JSON format and removes idle compute cost vs ECS/EC2 proxies. |
| **Amazon API Gateway (HTTP API v2 + JWT Authorizer)** | Exposes `POST /predict` with CORS and verifies Cognito ID tokens before invoking Lambda. | HTTP API v2 is ~70% cheaper than REST API v1 and drops unauthenticated traffic at the edge (`401`) without waking Lambda. |
| **Amazon Cognito (User Pool + Hosted UI PKCE)** | Provides managed authentication (email/password + optional Google IdP) without custom auth code. | Free Tier covers 10,000 MAUs (`$0`); Hosted UI OAuth2 PKCE avoids client secrets in browser JS. |
| **Amazon S3 + CloudFront (OAC)** | Hosts the static SPA securely over HTTPS with strict CSP and HSTS headers. | S3 website endpoints are public HTTP; rotating S3 presigned URLs break Cognito exact-URL callbacks. OAC keeps the bucket completely private. |
| **AWS CloudFormation + AWS CLI** | Reproducible, idempotent deployment and clean ordered teardown across teammate accounts. | CloudFormation handles atomic rollback, stack-level tagging, drift checks, and ordered VPC/CloudFront cleanup at `$0` cost. |

## 4. AWS Well-Architected 5-Pillar Alignment

| Pillar | Implementation in This Architecture |
| :--- | :--- |
| **Operational Excellence** | Hybrid CloudFormation (`infra/storage.yaml`, `infra/app.yaml`) + schema-versioned state (`STATE_SCHEMA_VERSION=1`), automated `verify.sh` smoke tests, and offline GitHub Actions CI (`cfn-lint`, `shellcheck`, unit & parity tests). |
| **Security** | Zero `0.0.0.0/0` Security Group rules, private S3 buckets (Public Access Block + `AES256` + `SecureTransport` Deny), CloudFront OAC + HSTS/CSP headers, Cognito ID-token JWT Authorizer, least-privilege IAM roles, SHA-256 dataset verification, and `0600` credential/parameter files. |
| **Reliability** | Multi-AZ private subnets (2 AZs), Serverless auto-scaling up to `MaxConcurrency=5`, opt-in `ml.m5.large` fallback if Serverless is unavailable, and ENI-aware exponential backoff during teardown. |
| **Performance Efficiency** | Built-in C++ BlazingText fastText training/inference (~20–50ms warm latency), shared `ml/text_norm.py` preprocessing, and CloudFront edge caching for static assets. |
| **Cost Optimization** | Zero NAT Gateway (`-$64/mo` saved), `$0` idle Serverless Inference, `$0` S3 Gateway Endpoint, API Gateway rate throttling (`10 rps / 20 burst`), and `--cost-only` / `--resume-cost-only` lifecycle commands (`$0.00/mo` between demos). |

## 5. Key Architectural Tradeoffs & Verified AWS Behaviors

1. **SageMaker Serverless `VpcConfig` Limitation:** AWS SageMaker Serverless Inference does not accept `VpcConfig` on the hosted model. We mitigate this by running Lambda in 2 private VPC subnets invoking SageMaker Runtime via PrivateLink (`com.amazonaws.<region>.sagemaker.runtime`) and running Training inside `VpcConfig` with `EnableNetworkIsolation=true`.
2. **VPC Lambda CloudWatch Logging:** Standard Python `logging` (`stdout`) from a VPC-attached Lambda is delivered by the AWS Lambda service plane using IAM `logs:*` permissions alone — no NAT Gateway or `com.amazonaws.<region>.logs` VPC Interface Endpoint is required (`$0`). Direct `boto3.client('logs')` API calls are avoided.
3. **Cognito ID Token vs. Access Token:** API Gateway HTTP API JWT Authorizer validates the JWT `aud` claim against `CognitoUserPoolClient`. Cognito ID tokens include `aud`, whereas Cognito Access tokens omit `aud` (carrying `client_id` instead). The SPA and `verify.sh` therefore send the Cognito ID token.
4. **CloudFront Default Certificate TLS Version:** AWS CloudFront ignores `MinimumProtocolVersion=TLSv1.2_2021` when using the default `*.cloudfront.net` certificate (`CloudFrontDefaultCertificate: true`). We enforce `redirect-to-https` and strict HSTS/CSP Response Headers (`$0`); enforcing TLS 1.2 minimum at the handshake requires attaching a custom domain and ACM certificate.
5. **Acyclic CloudFront CSP:** To avoid a circular CloudFormation dependency (`HttpApi` CORS references `CloudFrontDistribution.DomainName`), `CloudFrontResponseHeadersPolicy` constructs `connect-src` from region and deterministic Cognito domain parameters rather than referencing `HttpApi` directly.

### Endpoint Lifecycle State Machine (`scripts/02_endpoint.sh`)

```mermaid
stateDiagram-v2
    [*] --> CreatingModel : Versioned model + config
    CreatingModel --> ServerlessRejected : CreateEndpointConfig fails
    CreatingModel --> PollingStatus : CreateEndpoint or UpdateEndpoint

    PollingStatus --> InService : Status=InService and new cfg active
    PollingStatus --> UpdateRolledBackByAWS : Status=InService but old cfg active
    PollingStatus --> FailedNew : Status=Failed on fresh create
    PollingStatus --> FailedUpdate : Status=Failed on existing endpoint
    PollingStatus --> TimeoutError : Elapsed >= ENDPOINT_WAIT_TIMEOUT

    FailedNew --> DeleteNewEndpoint : Clean failed endpoint + new cfg/model
    DeleteNewEndpoint --> ServerlessRejected : If serverless mode
    DeleteNewEndpoint --> [*] : Non-serverless failure

    FailedUpdate --> RollbackToPrevConfig : UpdateEndpoint back to prev cfg
    RollbackToPrevConfig --> ServerlessRejected : Preserve live endpoint + old model
    UpdateRolledBackByAWS --> ServerlessRejected : Clean unused candidate cfg/model

    ServerlessRejected --> ProvisionedFallback : ALLOW_PROVISIONED_FALLBACK=true
    ServerlessRejected --> [*] : Fallback disabled (exit 1)
    ProvisionedFallback --> PollingStatus : Retry with ml.m5.large VpcConfig

    InService --> CleanupOldArtifacts : Delete superseded cfg/model
    CleanupOldArtifacts --> [*]
```
