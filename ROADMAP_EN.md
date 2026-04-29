# my-aws-ecs-lab — FastAPI on public ECS (EC2) with ALB

> Learning project: a "hello world" API in Python (FastAPI) running on **ECS on EC2** (Free Tier) and publicly exposed with an **Application Load Balancer**.
>
> **Plan date:** April 2026 — all versions revised as of this date.
>
> **English version:** [ROADMAP_EN.md](./ROADMAP_EN.md)

---

## 0. Stack and version decisions

### Fixed versions

| Component | Version | Source |
|---|---|---|
| Python | 3.13 | sweet spot ecosystem |
| FastAPI | 0.136.1 | https://pypi.org/project/fastapi/ |
| uvicorn | 0.46.0 | https://uvicorn.dev/release-notes/ |
| Colima | latest brew | macOS host runtime |
| Docker buildx | latest brew | required to cross-build amd64 from Apple Silicon |
| AWS CLI | v2 | |
| Terraform | >= 1.10 | required for S3 native locking (`use_lockfile`) |
| AWS provider | ~> 6.0 | |
| terraform-aws-modules/vpc | ~> 6.6 | v6.6.1 (2-Apr-2026) |
| ECS-Optimized AMI | Amazon Linux 2023 (`/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended`) | SSM data source, always the latest |
| EC2 instance type | **t3.micro** (amd64) | Free Tier: 750 hrs/month the first 12 months |

### Architectural decisions

| Decision | Reason |
|---|---|
| **ECS over EC2 (not Fargate)** | Real Free Tier with `t3.micro`. Fargate costs ~$9/month 24x7 at 0.25 vCPU/0.5GB and does NOT fall into Free Tier. The cost of "managing EC2" is reduced to 0 with SSM + ASG + capacity provider managed. |
| **`t3.micro` amd64 (not Graviton)** | The Free Tier promo for `t4g.small` ended in Dec-2025. The strict Free Tier option in 2026 is `t2.micro` or `t3.micro` (amd64). Trade-off: build with `buildx --platform=linux/amd64` from Apple Silicon (slow for QEMU but hello-world takes <1 min). |
| **`awsvpc` network mode** | Each task gets its own ENI and Security Group. It is the only mode supported by `targetType=ip` in the ALB and by most modern patterns. **Known trade-off:** `t3.micro` only supports **2 ENIs** (1 for host + 1 for tasks) → **1 task per instance**. Enough for hello-world; for more concurrency use `bridge` mode or go up to `t3.small` (3 ENIs). |
| **Capacity Provider with managed scaling** | ECS automatically scales the ASG when slots are missing. Without this, `desired_count > capacity` stays in `PROVISIONING` indefinitely. |
| **AL2023 ECS-Optimized AMI** | AL2 EOL is Jun-2026. AL2023 is the AMI recommended by AWS for ECS since 2024. We obtain it via SSM parameter so that Terraform always takes the latest one. |
| **Private VPCs + 1 NAT Gateway + S3 endpoint gateway** | The EC2 live in private and exit through NAT. **Not Free Tier** (~$32/month for NAT). The S3 endpoint is free and reduces ~80% of NAT traffic (ECR lives on top of S3). Alternative to NAT: `fck-nat` (~$5/month) — see Phase 4. |
| **ALB for public exhibition** | Free Tier eligible: 750 hrs/month + 15 LCU/month the first 12 months → $0 if you leave it alone. Supports native HTTP health checks (`/healthz`), path-based routing, and future integration with ACM/Route 53. |
| **SSM Session Manager (without SSH)** | EC2 does not have a public IP or KeyPair. Shell access via `aws ssm start-session`. No port 22, no known_hosts, no keys to rotate. |
| **ECR for image** | Free Tier: 500 MB/month for the first 12 months. Build locally with buildx → push to `<acct>.dkr.ecr.us-east-1.amazonaws.com/hello-api`. |
| **CloudWatch Logs for task stdout** | `awslogs` native ECS driver. Free Tier: 5 GB ingestion + 5 GB storage always (does not expire). |
| **IAM Task Role separate from Execution Role** | Standard AWS pattern: The **execution role** is used by the ECS agent to pull to ECR and push to CloudWatch. The **task role** is used by the app in runtime to call AWS APIs. |

---

## 1. Repo structure

```
my-aws-ecs-lab/
├── README.md
├── ROADMAP_ES.md                     # este archivo
├── ROADMAP_EN.md
├── LICENSE
├── .gitignore
├── app/                              # API Python (FastAPI hello world)
│   ├── Dockerfile
│   ├── pyproject.toml
│   ├── src/hello/__init__.py
│   ├── src/hello/main.py
│   └── tests/test_hello.py
└── infra/
    └── aws/
        ├── 00-bootstrap/             # state remoto (S3 con native locking) — Fase 3
        ├── 10-network/               # VPC + NAT — Fase 4
        ├── 20-ecr/                   # repo ECR — Fase 5
        ├── 30-ecs/                   # cluster + capacity provider + ASG — Fase 6
        └── 40-app/                   # task def + service + IAM + ALB — Fases 7 y 8
```

> **Note on split stacks:** we separate `30-ecs` (platform) from `40-app` (the app + ALB) to be able to destroy and recreate the app without touching the cluster. If a single stack is simpler for you, it is not a mortal sin — but the first time follow the split to see where the dependencies are.

---

## 2. Phase 0 — Local setup (Colima + buildx)

**Goal:** Have Docker daemon (Colima) and `buildx` ready to build amd64 images from Apple Silicon.

### Steps

```bash
# 0.1 Instalar tooling
brew install colima docker docker-buildx awscli terraform jq yq

# 0.2 Asegúrate de NO tener Docker Desktop activo (pelean por el socket)
# Si lo tienes, deshabilítalo o desinstálalo.

# 0.3 Levantar Colima
colima start --cpus 4 --memory 6 --disk 60

# 0.4 Verificar Docker context apunta a Colima
docker context use colima
docker info | grep -i name        # debe decir colima
docker run --rm hello-world

# 0.5 Habilitar buildx con soporte multi-arch (QEMU)
docker run --privileged --rm tonistiigi/binfmt --install all
docker-buildx create --name multi --use --bootstrap
docker-buildx ls                   # debe listar 'multi' como default y soportar linux/amd64,linux/arm64

# 0.6 Repo
mkdir -p ~/projects/my-aws-ecs-lab && cd ~/projects/my-aws-ecs-lab
git init
# .gitignore ya está copiado del lab anterior; revisalo.
```

### Validation

```bash
docker info >/dev/null && echo "ok docker"
docker-buildx inspect | grep -i platforms
terraform version
aws --version
```

###Commit

```
chore: project bootstrap with .gitignore and license
```

---

## 3. Phase 1 — Python + Docker App (amd64)

**Target:** FastAPI API with `/`, `/healthz`, `/readyz` running in a **linux/amd64** container (non-ARM — EC2 target is Intel).

### App code

The files `app/Dockerfile`, `app/pyproject.toml`, `app/src/hello/main.py` and `app/tests/test_hello.py` are already in the repo. **Do not modify them.** If you want to check them: they are hello-world FastAPI with healthchecks, they expose port 8080, they run as non-root UID 10001.

### Build amd64 from Apple Silicon

```bash
cd app

# Build local nativo (arm64) — solo para validar
docker build -t hello-api:0.1.0 .

# Probar local
docker run --rm -d -p 8080:8080 --name hello hello-api:0.1.0
curl localhost:8080/
curl localhost:8080/healthz
docker rm -f hello

# Tests Python (sin Docker)
python3 -m venv .venv && source .venv/bin/activate
pip install -e . pytest httpx
python -m pytest -q
deactivate
cd ..
```

### Build cross-platform amd64 (the one that goes to ECR)

> Repeat this step in Phase 5 when you have ECR created. Here we just verify that `buildx` produces a bootable amd64 image.

```bash
docker-buildx build \
  --platform linux/amd64 \
  -t hello-api:0.1.0-amd64 \
  --load \
  app/

# `--load` es importante: por default buildx no carga la imagen al daemon local.
# Verificar arch:
docker inspect hello-api:0.1.0-amd64 --format '{{.Architecture}}'
# debe decir: amd64

# Probar (correrá vía emulación QEMU; lento pero funciona):
docker run --rm -d -p 8080:8080 --name hello hello-api:0.1.0-amd64
curl localhost:8080/healthz
docker rm -f hello
```

### Validation

- `pytest` passes (2 tests).
- `docker inspect ... --format '{{.Architecture}}'` returns `amd64`.
- `curl localhost:8080/healthz` returns `{"ok":true}`.

###Commit

```
feat(app): hello-api fastapi with amd64 buildx target
```

---

## 4. Phase 2 — Local validation (without orchestrator)

**Goal:** validate that the container behaves well before putting it into AWS. There is no minikube or Helm — ECS is not Kubernetes.

### Steps

```bash
# Levantar
docker run --rm -d \
  -p 8080:8080 \
  -e APP_ENV=local-docker \
  --name hello \
  hello-api:0.1.0

# Validar endpoints
curl -s localhost:8080/ | jq
# {"message": "hello world", "env": "local-docker"}

curl -s localhost:8080/healthz | jq
# {"ok": true}

curl -s localhost:8080/readyz | jq
# {"ok": true}

# Ver logs (para anticiparse al formato que verás en CloudWatch)
docker logs hello

# Verificar que corre como no-root y no escribe en el filesystem read-only
docker exec hello id
# uid=10001 ...

docker rm -f hello
```

### Validation

- 3 endpoints respond 200.
- `id` inside the container gives UID 10001.

###Commit

```
docs(app): local docker validation steps
```

---

## 5. Phase 3 — Terraform bootstrap (AWS state)

**Objective:** S3 bucket versioned for state + locking, **specific to this lab**.

> **Without DynamoDB.** Since Terraform 1.10 the S3 backend does native locking with `use_lockfile = true` (a `.tflock` in the same bucket). Zero extra infra.
>
> **One bootstrap per lab.** Each lab has its own tfstate bucket (see name with `ecs-lab` below). Don't reuse the bucket between projects: you want to be able to destroy an entire lab—including its state—without affecting another.

### Steps

First prepare the local backend file (it is not versioned):

```bash
cp infra/aws/backend.hcl.example infra/aws/backend.hcl
# Edita infra/aws/backend.hcl con tu bucket y profile
```

```bash
aws configure --profile personal       # access key + secret + región us-east-1
export AWS_PROFILE=personal
aws sts get-caller-identity
mkdir -p infra/aws/00-bootstrap
```

**`infra/aws/00-bootstrap/main.tf`:**

```hcl
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" { region = "us-east-1" }

data "aws_caller_identity" "me" {}

resource "aws_s3_bucket" "tfstate" {
  bucket = "tfstate-ecs-lab-${data.aws_caller_identity.me.account_id}-us-east-1"
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

output "bucket" { value = aws_s3_bucket.tfstate.bucket }
```

> **Note:** this `00-bootstrap` stack does not use a remote backend — its state lives locally (it's the classic chicken and egg problem: the bucket that would store its state is being created by itself). Commit the local `terraform.tfstate` to the repo (or save it separately) so you don't lose control of the bucket if you recreate the machine. Since it only creates 4 trivial resources, recreating it from scratch is also an option.

```bash
cd infra/aws/00-bootstrap
terraform init
terraform apply
cd ../../..
```

### Validation

- `aws s3 ls | grep tfstate-ecs-lab-` show your bucket with versioning enabled.

###Commit

```
feat(infra): aws terraform bootstrap (s3 state with native locking)
```

---

## 6. Phase 4 — VPC + NAT

**Goal:** VPC with 3 AZs, public (for future ALB) and private (for EC2) subnets, 1 NAT Gateway, S3 endpoint gateway (free, reduces NAT traffic by pulling from ECR).

> **Cost:** ~$32/month for NAT (not Free Tier). fck-nat alternative ~$5/month — see note below. Do `terraform destroy` when not in use.

### Steps

**`infra/aws/10-network/main.tf`:**

```hcl
terraform {
  required_version = ">= 1.6"
  backend "s3" {
    key          = "10-network/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" { region = "us-east-1" }

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.6"

  name = "ecs-lab-vpc"
  cidr = "10.0.0.0/16"
  azs  = ["us-east-1a", "us-east-1b", "us-east-1c"]

  private_subnets = ["10.0.1.0/24", "10.0.2.0/24", "10.0.3.0/24"]
  public_subnets  = ["10.0.101.0/24", "10.0.102.0/24", "10.0.103.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true                # ahorro en lab
}

module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "~> 6.6"

  vpc_id = module.vpc.vpc_id

  endpoints = {
    s3 = {
      service         = "s3"
      service_type    = "Gateway"
      route_table_ids = module.vpc.private_route_table_ids
      tags            = { Name = "ecs-lab-s3-endpoint" }
    }
  }
}

# Alternativa más barata al NAT Gateway (~$5/mes vs $32):
# Reemplazá `enable_nat_gateway = true` por una NAT instance con fck-nat.
# Ver: https://github.com/RaJiska/terraform-aws-fck-nat

output "vpc_id"          { value = module.vpc.vpc_id }
output "private_subnets" { value = module.vpc.private_subnets }
output "public_subnets"  { value = module.vpc.public_subnets }
```

**`infra/aws/backend.hcl`:**

```hcl
bucket  = "tfstate-ecs-lab-<TU_ACCOUNT_ID>-us-east-1"
profile = "<TU_AWS_PROFILE>"   # opcional (recomendado para evitar 403 por perfil incorrecto)
```

```bash
cd infra/aws/10-network
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
cd ../../..
```

### Validation

- `aws ec2 describe-vpcs --filters Name=tag:Name,Values=ecs-lab-vpc` shows the VPC.
- `aws ec2 describe-nat-gateways --filter Name=state,Values=available` shows 1 NAT.

###Commit

```
feat(infra): aws vpc with private+public subnets and nat
```

---

## 7. Phase 5 — ECR + image push

**Objective:** create the ECR repo and upload the amd64 image that will run in ECS.

> **Why a separate stack:** the ECR repo persists between cluster re-creations. If you put it within `30-ecs`, each `terraform destroy` would delete the images and you would have to push again. Keep it at `20-ecr` let your flow be: destroy/recreate cluster without touching images.

### Steps

**`infra/aws/20-ecr/main.tf`:**

```hcl
terraform {
  required_version = ">= 1.6"
  backend "s3" {
    key          = "20-ecr/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" { region = "us-east-1" }

resource "aws_ecr_repository" "hello_api" {
  name                 = "hello-api"
  image_tag_mutability = "MUTABLE"          # facilita iterar; en prod usar IMMUTABLE

  image_scanning_configuration {
    scan_on_push = true
  }
}

# Política de lifecycle: borrar imágenes sin tag después de 1 día,
# y mantener solo las últimas 10 con tag.
resource "aws_ecr_lifecycle_policy" "hello_api" {
  repository = aws_ecr_repository.hello_api.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep last 10 tagged images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 10
        }
        action = { type = "expire" }
      }
    ]
  })
}

output "repository_url" { value = aws_ecr_repository.hello_api.repository_url }
```

```bash
cd infra/aws/20-ecr
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
cd ../../..
```

### Image push

```bash
ACCT=$(aws sts get-caller-identity --query Account --output text)
REGION=us-east-1
REPO="$ACCT.dkr.ecr.$REGION.amazonaws.com/hello-api"

aws ecr get-login-password --region $REGION | \
  docker login --username AWS --password-stdin $ACCT.dkr.ecr.$REGION.amazonaws.com

# Build amd64 + push (ECS corre en t3.micro = amd64)
docker-buildx build --platform linux/amd64 -t $REPO:0.1.0 --push app/

# Verificar
aws ecr describe-images --repository-name hello-api --region $REGION \
  --query 'imageDetails[].{tag:imageTags[0],pushedAt:imagePushedAt,arch:artifactMediaType}'
```

### Validation

- `aws ecr list-images --repository-name hello-api` shows the tag `0.1.0`.
- In the ECR console → the image appears as `linux/amd64`.

###Commit

```
feat(infra): aws ecr repo with lifecycle policy
```

---

## 8. Phase 6 — ECS Cluster on EC2 (capacity provider + ASG)

**Objective:** ECS cluster with 1 EC2 `t3.micro` living in a private subnet, registered to the cluster automatically via user data, managed by a capacity provider with managed scaling. Access via SSM (without SSH).

### 6.1 Stack Anatomy

What we are going to create here:

1. **`aws_ecs_cluster`** — the cluster (free, cluster only).
2. **`aws_iam_role` for EC2** — with `AmazonEC2ContainerServiceforEC2Role` (for registering to the cluster) and `AmazonSSMManagedInstanceCore` (for SSM).
3. **`aws_launch_template`** — defines the AMI (AL2023 ECS-Optimized via SSM data source), instance type, security group, IAM instance profile, and user data that EC2 registers to the cluster.
4. **`aws_autoscaling_group`** — 1 EC2 on private subnets. `min=1, max=2, desired=1`.
5. **`aws_ecs_capacity_provider`** — links the ASG to the cluster with managed scaling.
6. **`aws_ecs_cluster_capacity_providers`** — declares the capacity provider as the default of the cluster.
7. **`aws_security_group` for EC2** — egress all, ingress only from the ALB SG (created in Phase 8) on port 8080. For Phase 6/7 you leave it open to the VPC and restrict it in Phase 8.

### 6.2 Skeleton of `infra/aws/30-ecs/main.tf`

> I leave you the commented skeleton for you to complete. The idea is that you touch each block understanding what it does; don't copy-paste blindly.

```hcl
terraform {
  required_version = ">= 1.6"
  backend "s3" {
    key          = "30-ecs/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" { region = "us-east-1" }

variable "tfstate_bucket" { type = string }

data "terraform_remote_state" "network" {
  backend = "s3"
  config = {
    bucket = var.tfstate_bucket
    key    = "10-network/terraform.tfstate"
    region = "us-east-1"
  }
}

# 1. Cluster (free)
resource "aws_ecs_cluster" "this" {
  name = "ecs-lab"
  setting {
    name  = "containerInsights"
    value = "disabled"                       # CW Container Insights NO es free tier
  }
}

# 2. AMI ECS-optimized AL2023 (siempre la última)
data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id"
}

# 3. IAM para la EC2: permite registrarse al cluster + acceso SSM
data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ec2" {
  name               = "ecs-lab-ec2"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "ec2_ecs" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_role_policy_attachment" "ec2_ssm" {
  role       = aws_iam_role.ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ec2" {
  name = "ecs-lab-ec2"
  role = aws_iam_role.ec2.name
}

# 4. Security Group para la EC2
resource "aws_security_group" "ec2" {
  name        = "ecs-lab-ec2"
  description = "ECS tasks; ingress from ALB SG only (added in Fase 8)"
  vpc_id      = data.terraform_remote_state.network.outputs.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Ingress lo agregamos en Fase 8 desde el SG del ALB.
  # Mientras tanto, abierto desde dentro de la VPC para validar:
  ingress {
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"]
  }
}

# 5. Launch template
resource "aws_launch_template" "ecs" {
  name_prefix   = "ecs-lab-"
  image_id      = data.aws_ssm_parameter.ecs_ami.value
  instance_type = "t3.micro"

  iam_instance_profile { arn = aws_iam_instance_profile.ec2.arn }
  vpc_security_group_ids = [aws_security_group.ec2.id]

  # User data: registra la EC2 al cluster.
  # IMPORTANTE: AL2023 usa /etc/ecs/ecs.config + systemd, no /etc/init.
  user_data = base64encode(<<-EOF
    #!/bin/bash
    echo "ECS_CLUSTER=${aws_ecs_cluster.this.name}" >> /etc/ecs/ecs.config
    echo "ECS_ENABLE_CONTAINER_METADATA=true"      >> /etc/ecs/ecs.config
  EOF
  )

  # IMDSv2 obligatorio (security best practice; evita SSRF tipo Capital One).
  metadata_options {
    http_tokens                 = "required"
    http_endpoint               = "enabled"
    http_put_response_hop_limit = 2          # 2 = el contenedor también puede llegar a IMDS
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "ecs-lab-node" }
  }
}

# 6. ASG: 1 EC2 en privadas
resource "aws_autoscaling_group" "ecs" {
  name                = "ecs-lab"
  vpc_zone_identifier = data.terraform_remote_state.network.outputs.private_subnets

  min_size         = 1
  max_size         = 2
  desired_capacity = 1

  launch_template {
    id      = aws_launch_template.ecs.id
    version = "$Latest"
  }

  # Necesario para que el capacity provider pueda terminar instancias
  # cuando escala hacia abajo.
  protect_from_scale_in = true

  tag {
    key                 = "AmazonECSManaged"
    value               = ""
    propagate_at_launch = true
  }
}

# 7. Capacity Provider con managed scaling
resource "aws_ecs_capacity_provider" "asg" {
  name = "lab-asg-cp"

  auto_scaling_group_provider {
    auto_scaling_group_arn         = aws_autoscaling_group.ecs.arn
    managed_termination_protection = "ENABLED"

    managed_scaling {
      status                    = "ENABLED"
      target_capacity           = 100      # 100% utilization target en lab
      maximum_scaling_step_size = 1
      minimum_scaling_step_size = 1
    }
  }
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = [aws_ecs_capacity_provider.asg.name]

  default_capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.asg.name
    weight            = 100
    base              = 1
  }
}

output "cluster_name"     { value = aws_ecs_cluster.this.name }
output "ec2_security_group_id" { value = aws_security_group.ec2.id }
```

**`infra/aws/30-ecs/terraform.tfvars`:**

```hcl
tfstate_bucket = "tfstate-ecs-lab-<TU_ACCOUNT_ID>-us-east-1"
```

```bash
cd infra/aws/30-ecs
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
cd ../../..
```

### Validation

```bash
# 1. La EC2 está corriendo
aws ec2 describe-instances \
  --filters Name=tag:Name,Values=ecs-lab-node Name=instance-state-name,Values=running \
  --query 'Reservations[].Instances[].InstanceId'

# 2. Y se registró al cluster (esto puede tardar 1-2 min después del apply)
aws ecs list-container-instances --cluster ecs-lab
# Debe devolver 1 ARN.

# 3. Acceso por SSM
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=ecs-lab-node Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
aws ssm start-session --target $INSTANCE_ID
# Dentro: cat /etc/ecs/ecs.config debe mostrar ECS_CLUSTER=ecs-lab
# exit
```

> If `list-container-instances` is empty after 5 min, look at the agent logs with SSM:
> ```bash
> aws ssm start-session --target $INSTANCE_ID
> sudo cat /var/log/ecs/ecs-agent.log | tail -50
> ```
> The most common error is that the SG does not allow 443 egress to the ECS endpoint or that NAT is not routing.

###Commit

```
feat(infra): aws ecs cluster on ec2 with capacity provider
```

---

## 9. Phase 7 — Task Definition + Service + IAM (without ALB yet)

**Goal:** define the task, IAM roles, and create the service with `desired_count=1`. We validate without ALB first — accessing the task through its private IP via EC2.

### 7.1 Anatomy of the `40-app` stack

What goes here:

1. **`aws_iam_role` task execution** — used by the ECS agent for `ecr:GetAuthorizationToken`, `ecr:BatchGetImage`, and `logs:CreateLogStream`/`PutLogEvents`. Managed policy: `AmazonECSTaskExecutionRolePolicy`.
2. **`aws_iam_role` task role** — used by the app at runtime. For hello-world is empty; It exists so that you can later add permissions (e.g. `s3:GetObject` to a bucket).
3. **`aws_cloudwatch_log_group`** — `/ecs/hello-api`, retention 7 days.
4. **`aws_ecs_task_definition`** — mode `awsvpc`, 1 container `hello-api`, port 8080, log driver `awslogs`, healthcheck.
5. **`aws_ecs_service`** — `desired_count=1`, network config with SG (from Phase 6) and private, capacity provider strategy of the cluster.
6. (In Phase 8 the ALB and the `load_balancer` block of the service are added.)

### 7.2 Skeleton of `infra/aws/40-app/main.tf`

```hcl
terraform {
  required_version = ">= 1.6"
  backend "s3" {
    key          = "40-app/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" { region = "us-east-1" }

variable "tfstate_bucket" { type = string }
variable "image_tag"      { type = string, default = "0.1.0" }

data "aws_caller_identity" "me" {}
data "aws_region" "current" {}

data "terraform_remote_state" "network" {
  backend = "s3"
  config = {
    bucket = var.tfstate_bucket
    key    = "10-network/terraform.tfstate"
    region = "us-east-1"
  }
}

data "terraform_remote_state" "ecs" {
  backend = "s3"
  config = {
    bucket = var.tfstate_bucket
    key    = "30-ecs/terraform.tfstate"
    region = "us-east-1"
  }
}

locals {
  image = "${data.aws_caller_identity.me.account_id}.dkr.ecr.${data.aws_region.current.name}.amazonaws.com/hello-api:${var.image_tag}"
}

# 1. Task execution role (lo usa el AGENTE, no la app)
data "aws_iam_policy_document" "ecs_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "hello-api-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# 2. Task role (lo usa la APP en runtime; vacío por ahora)
resource "aws_iam_role" "task" {
  name               = "hello-api-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume.json
}

# 3. CloudWatch Logs
resource "aws_cloudwatch_log_group" "app" {
  name              = "/ecs/hello-api"
  retention_in_days = 7
}

# 4. Task definition
resource "aws_ecs_task_definition" "app" {
  family                   = "hello-api"
  network_mode             = "awsvpc"
  requires_compatibilities = ["EC2"]
  cpu                      = "256"      # 0.25 vCPU; en EC2 es soft (no se enforce)
  memory                   = "256"      # MB

  execution_role_arn = aws_iam_role.execution.arn
  task_role_arn      = aws_iam_role.task.arn

  container_definitions = jsonencode([
    {
      name      = "app"
      image     = local.image
      essential = true
      portMappings = [{
        containerPort = 8080
        hostPort      = 8080
        protocol      = "tcp"
      }]
      environment = [
        { name = "APP_ENV", value = "ecs" }
      ]
      healthCheck = {
        command     = ["CMD-SHELL", "curl -fsS http://127.0.0.1:8080/healthz || exit 1"]
        interval    = 30
        timeout     = 5
        retries     = 3
        startPeriod = 10
      }
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.app.name
          awslogs-region        = data.aws_region.current.name
          awslogs-stream-prefix = "app"
        }
      }
      readonlyRootFilesystem = true
      user                   = "10001"
      # IMPORTANTE: si readonlyRootFilesystem=true, montar /tmp como tmpfs:
      mountPoints = [
        { sourceVolume = "tmp", containerPath = "/tmp", readOnly = false }
      ]
    }
  ])

  volume {
    name = "tmp"
    # Sin host_path → emptyDir-equivalent en ECS
  }
}

# 5. Service
resource "aws_ecs_service" "app" {
  name            = "hello-api"
  cluster         = data.terraform_remote_state.ecs.outputs.cluster_name
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = 1

  capacity_provider_strategy {
    capacity_provider = "lab-asg-cp"
    weight            = 100
    base              = 1
  }

  network_configuration {
    subnets          = data.terraform_remote_state.network.outputs.private_subnets
    security_groups  = [data.terraform_remote_state.ecs.outputs.ec2_security_group_id]
    assign_public_ip = false
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # En Fase 8 agregamos:
  # load_balancer {
  #   target_group_arn = aws_lb_target_group.app.arn
  #   container_name   = "app"
  #   container_port   = 8080
  # }
  # depends_on = [aws_lb_listener.http]
}

output "log_group" { value = aws_cloudwatch_log_group.app.name }
```

```bash
cd infra/aws/40-app
terraform init -reconfigure -backend-config=../backend.hcl
terraform apply
cd ../../..
```

### Validation (without ALB)

```bash
# 1. El service tiene 1 task RUNNING
aws ecs describe-services --cluster ecs-lab --services hello-api \
  --query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount}'
# {"desired": 1, "running": 1, "pending": 0}

# 2. La IP privada del task
TASK_ARN=$(aws ecs list-tasks --cluster ecs-lab --service-name hello-api \
  --query 'taskArns[0]' --output text)

ENI=$(aws ecs describe-tasks --cluster ecs-lab --tasks $TASK_ARN \
  --query 'tasks[0].attachments[0].details[?name==`networkInterfaceId`].value' \
  --output text)

PRIVATE_IP=$(aws ec2 describe-network-interfaces --network-interface-ids $ENI \
  --query 'NetworkInterfaces[0].PrivateIpAddress' --output text)

echo "Task IP privada: $PRIVATE_IP"

# 3. Curl desde la EC2 (vía SSM, ya que la IP es privada)
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=ecs-lab-node Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

aws ssm start-session --target $INSTANCE_ID
# Dentro:
curl -s http://<PRIVATE_IP>:8080/healthz
# {"ok":true}
exit

# 4. Ver logs en CloudWatch
aws logs tail /ecs/hello-api --since 5m
```

###Commit

```
feat(app): hello-api ecs service with cloudwatch logs
```

---

## 10. Phase 8 — Public exhibition with ALB

**Objective:** `curl http://<dns-del-alb>/healthz` works from the Internet.

### 8.1 Anatomy

Resources to add to the `40-app` stack:

1. **`aws_security_group` from ALB** — ingress 80 from `0.0.0.0/0` (or your IP/32 if you want to restrict), egress all.
2. **Ingress rule in the EC2 SG** — allow 8080 from the ALB SG.
3. **`aws_lb`** — ALB on public subnets.
4. **`aws_lb_target_group`** — `target_type=ip` (required with awsvpc), health check in `/healthz`.
5. **`aws_lb_listener`** — port 80, HTTP, forward to target group.
6. **Modification of `aws_ecs_service`** — add the `load_balancer { ... }` block and `depends_on` of the listener.

### 8.2 `40-app` stack diff

Add to the end of `main.tf`:

```hcl
# 1. SG del ALB
resource "aws_security_group" "alb" {
  name        = "hello-api-alb"
  description = "Public ingress to ALB"
  vpc_id      = data.terraform_remote_state.network.outputs.vpc_id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]    # restringe a tu IP/32 si quieres
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# 2. Permitir tráfico del ALB a la EC2/task en 8080
resource "aws_security_group_rule" "ec2_from_alb" {
  type                     = "ingress"
  from_port                = 8080
  to_port                  = 8080
  protocol                 = "tcp"
  source_security_group_id = aws_security_group.alb.id
  security_group_id        = data.terraform_remote_state.ecs.outputs.ec2_security_group_id
  description              = "ALB to ECS tasks"
}

# 3. ALB
resource "aws_lb" "this" {
  name               = "hello-api"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = data.terraform_remote_state.network.outputs.public_subnets
}

# 4. Target group: target_type=ip es OBLIGATORIO con awsvpc
resource "aws_lb_target_group" "app" {
  name        = "hello-api"
  port        = 8080
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = data.terraform_remote_state.network.outputs.vpc_id

  health_check {
    path                = "/healthz"
    healthy_threshold   = 2
    unhealthy_threshold = 2
    interval            = 15
    timeout             = 5
    matcher             = "200"
  }

  deregistration_delay = 10
}

# 5. Listener
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

output "alb_dns" { value = aws_lb.this.dns_name }
```

And modify `aws_ecs_service.app`:

```hcl
resource "aws_ecs_service" "app" {
  # ... lo de la Fase 7 ...

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "app"
    container_port   = 8080
  }

  depends_on = [aws_lb_listener.http]
}
```

```bash
cd infra/aws/40-app
terraform apply

# Tomar el DNS público del ALB:
ALB=$(terraform output -raw alb_dns)
echo "URL pública: http://$ALB"
cd ../../..
```

### 8.3 Validation

```bash
# Esperar 1-2 min hasta que el target esté healthy:
TG_ARN=$(aws elbv2 describe-target-groups --names hello-api --query 'TargetGroups[0].TargetGroupArn' --output text)
aws elbv2 describe-target-health --target-group-arn $TG_ARN \
  --query 'TargetHealthDescriptions[].{ip:Target.Id,state:TargetHealth.State}'
# state debe ser "healthy"

# Curl desde tu laptop:
curl http://$ALB/healthz
# {"ok":true}

curl http://$ALB/
# {"message":"hello world","env":"ecs"}
```

### 8.4 Resulting architecture

```
Internet
   │  port 80
   ▼
[ ALB en public subnets ]            ← Free Tier 12mo
   │  port 8080
   ▼
[ Task ECS en private subnet ]        ← ENI propia (awsvpc), SG separado
   │
   ▼
[ EC2 t3.micro registrada al cluster ]
```

###Commit

```
feat(infra): expose hello-api via aws alb
```

---

## 11. Appendices

### A. Daily commands

```bash
# Levantar todo desde cero después de reboot (Fase 0+1 ya hechas)
colima start

# Construir y hacer push de la nueva versión:
ACCT=$(aws sts get-caller-identity --query Account --output text)
docker-buildx build --platform linux/amd64 \
  -t $ACCT.dkr.ecr.us-east-1.amazonaws.com/hello-api:0.1.1 \
  --push app/

# Deploy: actualizar la task definition y forzar nuevo deployment
cd infra/aws/40-app
terraform apply -var image_tag=0.1.1
aws ecs update-service --cluster ecs-lab --service hello-api --force-new-deployment
cd ../../..

# Pausar (apagar EC2 sin destruir state)
# Desde la consola del ASG: poner desired_capacity=0
# O por CLI:
aws autoscaling update-auto-scaling-group --auto-scaling-group-name ecs-lab \
  --desired-capacity 0 --min-size 0
# Volver a prender:
aws autoscaling update-auto-scaling-group --auto-scaling-group-name ecs-lab \
  --desired-capacity 1 --min-size 1

# Ver logs en vivo
aws logs tail /ecs/hello-api --follow

# SSH-equivalent (SSM)
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=ecs-lab-node Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
aws ssm start-session --target $INSTANCE_ID
```

### B. Destroy AWS (DO NOT forget)

**Recommended:** Use the repo script to destroy in order, flush ECR, and check ENIs before lowering the VPC.

```bash
# Opción recomendada (automatizada)
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh

# Incluir también 00-bootstrap (borra bucket/state del lab)
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh --with-bootstrap

# Solo validar ENIs huérfanos (sin destroy)
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh --only-recovery
```

**Manual alternative (if you don't use script):** order matters. The ALB has ENIs in the VPC; If you destroy the VPC first, the destroy may hang.

```bash
cd infra/aws/40-app && terraform destroy -auto-approve && cd -
cd infra/aws/30-ecs && terraform destroy -auto-approve && cd -
cd infra/aws/20-ecr && terraform destroy -auto-approve && cd -
cd infra/aws/10-network && terraform destroy -auto-approve && cd -
# 00-bootstrap se puede dejar para reutilizar el backend remoto
```

### C. Frequent troubleshooting

| Symptom | Probable cause | Fix |
|---|---|---|
| Task `STOPPED` with `CannotPullContainerError` | EC2 cannot pull from ECR | Verify (a) that NAT exists and EC2 is private with a route to the NAT, (b) that the execution role has `AmazonECSTaskExecutionRolePolicy`, (c) that the repo and tag exist (`aws ecr describe-images`) |
| Task `STOPPED` with `exec format error` in logs | ARM64 image running on t3.micro (amd64) | Re-build with `docker-buildx build --platform linux/amd64 --push` |
| `desired_count=1, running_count=0` undefined | ASG does not have capacity or EC2 did not register to the cluster | `aws ecs list-container-instances --cluster ecs-lab` should return ≥1; but see `/var/log/ecs/ecs-agent.log` for SSM |
| Service `RESOURCE:ENI` in events | t3.micro stops at 1 awsvpc task per ENI available. If the deployment wants 1 new + 1 old simultaneous (rolling), it needs 2 ENIs and there is only 1 free | Lower `deployment_minimum_healthy_percent` to `0` during deploy or raise it to t3.small |
| ALB target `unhealthy` | Health check fails. App did not lift, SG blocks, or wrong path | (1) `aws logs tail /ecs/hello-api`, (2) check SG rule from step 8.2 point 2, (3) `health_check.path = "/healthz"` |
| `terraform destroy` hangs in VPC | ALB or ENIs of tasks still exist | Destroy in the order of Appendix B; if already hung, clear the ALB manually from the console and retry |
| `aws ssm start-session` fails with `TargetNotConnected` | SSM agent is not running or IAM is missing | (1) Wait 2 min after boot, (2) check `AmazonSSMManagedInstanceCore` in the role, (3) check that EC2 can reach `ssm.us-east-1.amazonaws.com` (NAT active) |

### D. Checklist by phase

- [ ] Fase 0: Colima + buildx ok, `docker-buildx ls` lista plataformas amd64+arm64
- [ ] Fase 1: `pytest` pasa; imagen amd64 verificada con `docker inspect`
- [ ] Fase 2: 3 endpoints responden 200 desde `docker run` local
- [ ] Fase 3: bucket S3 con versioning enabled existe
- [ ] Fase 4: VPC + 1 NAT + Gateway endpoint S3
- [ ] Fase 5: imagen `0.1.0` en ECR como `linux/amd64`
- [ ] Fase 6: `aws ecs list-container-instances --cluster ecs-lab` devuelve 1 ARN; SSM funciona
- [ ] Fase 7: `aws logs tail /ecs/hello-api` muestra logs de la app; curl interno desde la EC2 a la IP del task devuelve `{"ok":true}`
- [ ] Fase 8: `curl http://$ALB/healthz` desde Internet devuelve `{"ok":true}`

### E. References

- ECS docs: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/Welcome.html
- ECS-Optimized AL2023 AMI: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/al2023ami.html
- Capacity Providers: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/cluster-capacity-providers.html
- awsvpc network mode: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-networking-awsvpc.html
- ENI limits per instance type: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-eni.html#AvailableIpPerENI
- terraform-aws-vpc: https://github.com/terraform-aws-modules/terraform-aws-vpc
- AWS Free Tier: https://aws.amazon.com/free/
- FastAPI: https://fastapi.tiangolo.com

### F. Approximate costs (us-east-1)

| Resource | USD/month (24×7) | Free Tier 12th |
|---|---|---|
| ECS cluster | $0 | yes (always free) |
| 1× t3.micro | ~$8 | **$0** (750 hrs/month) |
| EBS root 30 GB gp3 | ~$2.40 | $0 up to 30GB |
| NAT Gateway (single) | ~$32 | NOT |
| ↳ alternative: fck-nat (`t4g.nano`) | ~$5 | NOT |
| S3 endpoint gateway | $0 | always free |
| ECR (~500MB) | ~$0.05 | $0 up to 500 MB |
| ALB | ~$18 | **$0** (750 hrs/month + 15 LCU) |
| CloudWatch Logs (~1GB) | ~$0.50 | $0 up to 5 GB ingest + 5 GB store |
| Data Transfer Out (<10GB) | ~$1 | $0 up to 100 GB/month |
| **24/7 with NAT (strict Free Tier)** | **~$36** | NAT is the only material charge |
| **24/7 with fck-nat** | **~$9** | |
| **Short sessions (apply → study → destroy)** | **~$3-5** | |

**Free Tier Conclusion:** the only piece that gets you out of the real Free Tier is the **NAT Gateway** (~$32/month). If you do `terraform destroy` when not studying, the actual cost drops to ~$3-5/month. If you want strict 24x7 Free Tier without destroying, replace the NAT with fck-nat (~$5/month) or reorganize the VPC so that the EC2 lives in public (zero NAT, at the cost of exposing the host directly).

---

**Last note:** each phase is a closed PR. Don't skip phases. When in doubt, `terraform destroy` and start again — that's exactly what you want to practice.
