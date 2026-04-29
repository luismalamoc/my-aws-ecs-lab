# my-aws-ecs-lab — Public FastAPI on ECS (EC2) with ALB

> Learning project: a Python FastAPI "hello world" API running on **ECS on EC2** (Free Tier-friendly compute) and exposed publicly with an **Application Load Balancer**.
>
> **Plan date:** April 2026.

---

## 0. Stack Decisions and Versions

### Pinned Versions

| Component | Version |
|---|---|
| Python | 3.13 |
| FastAPI | 0.136.1 |
| uvicorn | 0.46.0 |
| AWS CLI | v2 |
| Terraform | >= 1.10 |
| AWS provider | ~> 6.0 |
| VPC module | ~> 6.6 |
| ECS AMI | AL2023 ECS-optimized via SSM |
| EC2 type | `t3.micro` (amd64) |

### Core Architecture Choices

- **ECS on EC2 (not Fargate):** best for a low-cost lab with direct EC2 control.
- **`t3.micro` amd64:** aligns with Free Tier constraints.
- **`awsvpc` mode:** modern ECS networking and ALB `target_type=ip` compatibility.
- **Capacity Provider + ASG:** ECS can request compute capacity automatically.
- **Private subnets + NAT:** secure outbound access from ECS instances.
- **SSM Session Manager:** no SSH keys, no public EC2 IP required.

---

## 1. Repository Layout

```text
my-aws-ecs-lab/
├── README.md
├── ROADMAP_ES.md
├── ROADMAP_EN.md
├── LICENSE
├── app/
│   ├── Dockerfile
│   ├── pyproject.toml
│   ├── src/hello/main.py
│   └── tests/test_hello.py
└── infra/aws/
    ├── 00-bootstrap/
    ├── 10-network/
    ├── 20-ecr/
    ├── 30-ecs/
    └── 40-app/
```

---

## 2. Phase 0 — Local Setup (Colima + Buildx)

**Goal:** prepare Docker and cross-build support for `linux/amd64`.

```bash
brew install colima docker docker-buildx awscli terraform jq yq
colima start --cpus 4 --memory 6 --disk 60
docker context use colima
docker run --rm hello-world

docker run --privileged --rm tonistiigi/binfmt --install all
docker-buildx create --name multi --use --bootstrap
docker-buildx ls
```

Validation:
- `docker info` works.
- `docker-buildx inspect` shows `linux/amd64`.

---

## 3. Phase 1 — FastAPI App + Docker

**Goal:** run a simple FastAPI service in container form.

Expected endpoints:
- `/` returns hello payload.
- `/healthz` returns health status.
- `/readyz` returns readiness status.

```bash
cd app
docker build -t hello-api:0.1.0 .
docker run --rm -d -p 8080:8080 --name hello hello-api:0.1.0
curl localhost:8080/
curl localhost:8080/healthz
docker rm -f hello
```

Run tests:

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -e . pytest httpx
python -m pytest -q
deactivate
```

---

## 4. Phase 2 — Local Validation

**Goal:** confirm runtime behavior before AWS deployment.

```bash
docker run --rm -d -p 8080:8080 -e APP_ENV=local-docker --name hello hello-api:0.1.0
curl -s localhost:8080/ | jq
curl -s localhost:8080/healthz | jq
curl -s localhost:8080/readyz | jq
docker logs hello
docker exec hello id
docker rm -f hello
```

Validation:
- All endpoints return HTTP 200.
- Container runs as non-root user (UID `10001`).

---

## 5. Phase 3 — Terraform Bootstrap

**Goal:** create S3 backend bucket for Terraform state and locking.

```bash
cp infra/aws/backend.hcl.example infra/aws/backend.hcl
aws configure --profile personal
export AWS_PROFILE=personal
aws sts get-caller-identity
```

From `infra/aws/00-bootstrap`, create:
- S3 bucket
- bucket versioning
- SSE encryption
- public access block

Then:

```bash
cd infra/aws/00-bootstrap
terraform init
terraform apply
```

---

## 6. Phase 4 — VPC + NAT + S3 Endpoint

**Goal:** create networking foundation.

Main outputs:
- VPC (`10.0.0.0/16`)
- 3 public subnets
- 3 private subnets
- single NAT Gateway
- S3 gateway endpoint

```bash
cd infra/aws/10-network
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
```

---

## 7. Phase 5 — ECR + Image Push

**Goal:** host container images in ECR.

```bash
cd infra/aws/20-ecr
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
```

Build and push amd64 image:

```bash
ACCT=$(aws sts get-caller-identity --query Account --output text)
REGION=us-east-1
REPO="$ACCT.dkr.ecr.$REGION.amazonaws.com/hello-api"

aws ecr get-login-password --region $REGION | docker login --username AWS --password-stdin $ACCT.dkr.ecr.$REGION.amazonaws.com
docker-buildx build --platform linux/amd64 -t $REPO:0.1.0 --push app/
```

---

## 8. Phase 6 — ECS Cluster on EC2

**Goal:** create ECS cluster with EC2 capacity provider.

From `infra/aws/30-ecs`, provision:
- ECS cluster
- IAM role + instance profile for ECS node
- launch template (AL2023 ECS AMI)
- Auto Scaling Group
- ECS capacity provider

```bash
cd infra/aws/30-ecs
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
```

Validation:

```bash
aws ecs list-container-instances --cluster ecs-lab
```

---

## 9. Phase 7 — Task Definition + ECS Service

**Goal:** deploy the app to ECS before exposing it publicly.

From `infra/aws/40-app`, create:
- task execution role
- task role
- CloudWatch log group
- task definition
- ECS service (`desired_count=1`)

```bash
cd infra/aws/40-app
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
```

Validation:

```bash
aws ecs describe-services --cluster ecs-lab --services hello-api \
  --query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount}'
```

---

## 10. Phase 8 — Public Exposure with ALB

**Goal:** make the service available from the internet.

Add to `infra/aws/40-app`:
- ALB security group
- ALB resource
- target group (`target_type=ip`)
- listener on port 80
- ECS service `load_balancer` block

Apply:

```bash
cd infra/aws/40-app
terraform apply
ALB=$(terraform output -raw alb_dns)
curl "http://$ALB/healthz"
curl "http://$ALB/"
```

---

## 11. Operations and Cleanup

### Daily Workflow

```bash
colima start
```

Build and push a new version:

```bash
ACCT=$(aws sts get-caller-identity --query Account --output text)
docker-buildx build --platform linux/amd64 \
  -t $ACCT.dkr.ecr.us-east-1.amazonaws.com/hello-api:0.1.1 \
  --push app/
```

Deploy:

```bash
cd infra/aws/40-app
terraform apply -var image_tag=0.1.1
aws ecs update-service --cluster ecs-lab --service hello-api --force-new-deployment
```

### Destroy Resources

Recommended:

```bash
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh
```

Also destroy bootstrap resources:

```bash
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh --with-bootstrap
```

Manual destroy order (important):
1. `40-app`
2. `30-ecs`
3. `20-ecr`
4. `10-network`

---

## Troubleshooting Quick Notes

- `CannotPullContainerError`: verify NAT, execution role policy, and ECR image tag.
- `exec format error`: image architecture mismatch; rebuild with `--platform linux/amd64`.
- ALB target unhealthy: verify `/healthz`, SG rules, and app logs.
- SSM `TargetNotConnected`: wait after boot, confirm IAM role, and outbound access.

---

## Cost Snapshot (us-east-1)

- ECS cluster: $0
- `t3.micro`: Free Tier eligible (first 12 months)
- NAT Gateway: main recurring cost
- ALB: Free Tier eligible (first 12 months)

Use destroy/teardown when not practicing to keep monthly spend low.
