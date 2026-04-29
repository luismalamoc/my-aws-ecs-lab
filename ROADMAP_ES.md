# my-aws-ecs-lab — FastAPI en ECS (EC2) público con ALB

> Proyecto de aprendizaje: una API "hello world" en Python (FastAPI) corriendo en **ECS sobre EC2** (Free Tier) y expuesta públicamente con un **Application Load Balancer**.
>
> **Fecha del plan:** Abril 2026 — todas las versiones revisadas a esta fecha.
>
> **Versión en inglés:** [ROADMAP_EN.md](./ROADMAP_EN.md)

---

## 0. Decisiones de stack y versiones

### Versiones fijadas

| Componente | Versión | Fuente |
|---|---|---|
| Python | 3.13 | sweet spot ecosistema |
| FastAPI | 0.136.1 | https://pypi.org/project/fastapi/ |
| uvicorn | 0.46.0 | https://uvicorn.dev/release-notes/ |
| Colima | latest brew | macOS host runtime |
| Docker buildx | latest brew | requerido para cross-build amd64 desde Apple Silicon |
| AWS CLI | v2 | |
| Terraform | >= 1.10 | requerido para S3 native locking (`use_lockfile`) |
| AWS provider | ~> 6.0 | |
| terraform-aws-modules/vpc | ~> 6.6 | v6.6.1 (2-abr-2026) |
| ECS-Optimized AMI | Amazon Linux 2023 (`/aws/service/ecs/optimized-ami/amazon-linux-2023/recommended`) | data source SSM, siempre la última |
| EC2 instance type | **t3.micro** (amd64) | Free Tier: 750 hrs/mes los primeros 12 meses |

### Decisiones arquitectónicas

| Decisión | Motivo |
|---|---|
| **ECS sobre EC2 (no Fargate)** | Free Tier real con `t3.micro`. Fargate cuesta ~$9/mes 24×7 a 0.25 vCPU/0.5GB y NO entra en Free Tier. El costo de "administrar la EC2" se reduce a 0 con SSM + ASG + capacity provider managed. |
| **`t3.micro` amd64 (no Graviton)** | El promo Free Tier de `t4g.small` terminó en dic-2025. La opción Free Tier estricta en 2026 es `t2.micro` o `t3.micro` (amd64). Trade-off: build con `buildx --platform=linux/amd64` desde Apple Silicon (lento por QEMU pero hello-world tarda <1 min). |
| **`awsvpc` network mode** | Cada task obtiene su propia ENI y Security Group. Es el único modo soportado por `targetType=ip` en el ALB y por la mayoría de patrones modernos. **Trade-off conocido:** `t3.micro` solo soporta **2 ENIs** (1 para el host + 1 para tasks) → **1 task por instancia**. Suficiente para hello-world; para más concurrencia usar `bridge` mode o subir a `t3.small` (3 ENIs). |
| **Capacity Provider con managed scaling** | ECS escala el ASG automáticamente cuando faltan slots. Sin esto, `desired_count > capacity` se queda en `PROVISIONING` indefinidamente. |
| **AL2023 ECS-Optimized AMI** | AL2 EOL es jun-2026. AL2023 es la AMI recomendada por AWS para ECS desde 2024. La obtenemos vía SSM parameter para que Terraform siempre tome la última. |
| **VPC privadas + 1 NAT Gateway + Gateway endpoint S3** | Las EC2 viven en privadas y salen por NAT. **No es Free Tier** (~$32/mes el NAT). El endpoint S3 es gratis y reduce ~80% del tráfico de NAT (ECR vive sobre S3). Alternativa al NAT: `fck-nat` (~$5/mes) — ver Fase 4. |
| **ALB para exposición pública** | Free Tier eligible: 750 hrs/mes + 15 LCU/mes los primeros 12 meses → $0 si lo dejas solo. Soporta health checks HTTP nativos (`/healthz`), path-based routing, y futura integración con ACM/Route 53. |
| **SSM Session Manager (sin SSH)** | La EC2 no tiene IP pública ni KeyPair. Acceso shell vía `aws ssm start-session`. Sin puerto 22, sin known_hosts, sin keys que rotar. |
| **ECR para imagen** | Free Tier: 500 MB/mes los primeros 12 meses. Build local con buildx → push a `<acct>.dkr.ecr.us-east-1.amazonaws.com/hello-api`. |
| **CloudWatch Logs para stdout del task** | `awslogs` driver nativo de ECS. Free Tier: 5 GB ingestion + 5 GB storage siempre (no expira). |
| **IAM Task Role separado del Execution Role** | Patrón AWS estándar: el **execution role** lo usa el agente ECS para hacer pull a ECR y push a CloudWatch. El **task role** lo usa la app en runtime para llamar APIs de AWS. |

---

## 1. Estructura del repo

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

> **Nota sobre split de stacks:** separamos `30-ecs` (plataforma) de `40-app` (la app + ALB) para poder destruir y recrear la app sin tocar el cluster. Si te queda más simple un solo stack, no es pecado mortal — pero la primera vez sigue el split para ver dónde están las dependencias.

---

## 2. Fase 0 — Setup local (Colima + buildx)

**Objetivo:** Tener Docker daemon (Colima) y `buildx` listos para construir imágenes amd64 desde Apple Silicon.

### Pasos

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

### Validación

```bash
docker info >/dev/null && echo "ok docker"
docker-buildx inspect | grep -i platforms
terraform version
aws --version
```

### Commit

```
chore: project bootstrap with .gitignore and license
```

---

## 3. Fase 1 — App Python + Docker (amd64)

**Objetivo:** API FastAPI con `/`, `/healthz`, `/readyz` corriendo en un contenedor **linux/amd64** (no ARM — la EC2 destino es Intel).

### Código de la app

Los archivos `app/Dockerfile`, `app/pyproject.toml`, `app/src/hello/main.py` y `app/tests/test_hello.py` ya están en el repo. **No los modifiques.** Si quieres revisarlos: son hello-world FastAPI con healthchecks, exponen el puerto 8080, corren como UID 10001 no-root.

### Build amd64 desde Apple Silicon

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

### Build cross-platform amd64 (el que va a ECR)

> Este paso lo repites en la Fase 5 cuando tengas ECR creado. Aquí solo verificamos que `buildx` produce una imagen amd64 que arranca.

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

### Validación

- `pytest` pasa (2 tests).
- `docker inspect ... --format '{{.Architecture}}'` devuelve `amd64`.
- `curl localhost:8080/healthz` devuelve `{"ok":true}`.

### Commit

```
feat(app): hello-api fastapi with amd64 buildx target
```

---

## 4. Fase 2 — Validación local (sin orquestador)

**Objetivo:** validar que el contenedor se comporta bien antes de meterlo en AWS. No hay minikube ni Helm — ECS no es Kubernetes.

### Pasos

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

### Validación

- 3 endpoints responden 200.
- `id` dentro del contenedor da UID 10001.

### Commit

```
docs(app): local docker validation steps
```

---

## 5. Fase 3 — Terraform bootstrap (AWS state)

**Objetivo:** Bucket S3 versionado para state + locking, **propio de este lab**.

> **Sin DynamoDB.** Desde Terraform 1.10 el backend S3 hace locking nativo con `use_lockfile = true` (un `.tflock` en el mismo bucket). Cero infra extra.
>
> **Un bootstrap por lab.** Cada laboratorio tiene su propio bucket de tfstate (ver el nombre con `ecs-lab` abajo). No reutilices el bucket entre proyectos: quieres poder destruir un lab entero —incluido su state— sin afectar a otro.

### Pasos

Primero prepara el archivo local de backend (no se versiona):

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

> **Nota:** este stack `00-bootstrap` no usa backend remoto — su state vive local (es el clásico problema del huevo y la gallina: el bucket que guardaría su state lo está creando él mismo). Haz commit del `terraform.tfstate` local al repo (o guárdalo aparte) para no perder el control del bucket si recreas la máquina. Como solo crea 4 recursos triviales, recrearlo desde cero también es opción.

```bash
cd infra/aws/00-bootstrap
terraform init
terraform apply
cd ../../..
```

### Validación

- `aws s3 ls | grep tfstate-ecs-lab-` muestra tu bucket con versioning enabled.

### Commit

```
feat(infra): aws terraform bootstrap (s3 state with native locking)
```

---

## 6. Fase 4 — VPC + NAT

**Objetivo:** VPC con 3 AZs, subnets públicas (para el ALB futuro) y privadas (para las EC2), 1 NAT Gateway, Gateway endpoint S3 (gratis, reduce tráfico de NAT al hacer pull desde ECR).

> **Costo:** ~$32/mes el NAT (no Free Tier). Alternativa fck-nat ~$5/mes — ver nota abajo. Haz `terraform destroy` cuando no estés usando.

### Pasos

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

### Validación

- `aws ec2 describe-vpcs --filters Name=tag:Name,Values=ecs-lab-vpc` muestra la VPC.
- `aws ec2 describe-nat-gateways --filter Name=state,Values=available` muestra 1 NAT.

### Commit

```
feat(infra): aws vpc with private+public subnets and nat
```

---

## 7. Fase 5 — ECR + push de la imagen

**Objetivo:** crear el repo ECR y subir la imagen amd64 que va a correr en ECS.

> **Por qué un stack separado:** el repo ECR persiste entre re-creaciones del cluster. Si lo metieras dentro de `30-ecs`, cada `terraform destroy` te borraría las imágenes y tendrías que hacer push otra vez. Mantenerlo en `20-ecr` deja que tu flujo sea: destruir/recrear cluster sin tocar imágenes.

### Pasos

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

### Push de la imagen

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

### Validación

- `aws ecr list-images --repository-name hello-api` muestra el tag `0.1.0`.
- En la consola de ECR → la imagen aparece como `linux/amd64`.

### Commit

```
feat(infra): aws ecr repo with lifecycle policy
```

---

## 8. Fase 6 — ECS Cluster on EC2 (capacity provider + ASG)

**Objetivo:** cluster ECS con 1 EC2 `t3.micro` viviendo en una subnet privada, registrada al cluster automáticamente vía user data, manejada por un capacity provider con managed scaling. Acceso por SSM (sin SSH).

### 6.1 Anatomía del stack

Lo que vamos a crear aquí:

1. **`aws_ecs_cluster`** — el cluster (gratis, solo agrupa).
2. **`aws_iam_role` para la EC2** — con `AmazonEC2ContainerServiceforEC2Role` (para registrarse al cluster) y `AmazonSSMManagedInstanceCore` (para SSM).
3. **`aws_launch_template`** — define la AMI (AL2023 ECS-Optimized vía SSM data source), instance type, security group, IAM instance profile, y user data que registra la EC2 al cluster.
4. **`aws_autoscaling_group`** — 1 EC2 en subnets privadas. `min=1, max=2, desired=1`.
5. **`aws_ecs_capacity_provider`** — vincula el ASG al cluster con managed scaling.
6. **`aws_ecs_cluster_capacity_providers`** — declara el capacity provider como default del cluster.
7. **`aws_security_group` para EC2** — egress all, ingress solo desde el SG del ALB (creado en Fase 8) en el puerto 8080. Para Fase 6/7 lo dejas abierto a la VPC y lo restringes en Fase 8.

### 6.2 Skeleton de `infra/aws/30-ecs/main.tf`

> Te dejo el esqueleto comentado para que lo completes tú. La idea es que toques cada bloque entendiendo qué hace; no copy-paste a ciegas.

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

### Validación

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

> Si `list-container-instances` está vacío después de 5 min, mira los logs del agente con SSM:
> ```bash
> aws ssm start-session --target $INSTANCE_ID
> sudo cat /var/log/ecs/ecs-agent.log | tail -50
> ```
> El error más común es que el SG no permite egress 443 al endpoint de ECS o que el NAT no está routeando.

### Commit

```
feat(infra): aws ecs cluster on ec2 with capacity provider
```

---

## 9. Fase 7 — Task Definition + Service + IAM (sin ALB todavía)

**Objetivo:** definir la task, IAM roles, y crear el service con `desired_count=1`. Validamos sin ALB primero — accediendo al task por su IP privada vía la EC2.

### 7.1 Anatomía del stack `40-app`

Lo que va aquí:

1. **`aws_iam_role` task execution** — usado por el agente ECS para `ecr:GetAuthorizationToken`, `ecr:BatchGetImage`, y `logs:CreateLogStream`/`PutLogEvents`. Política managed: `AmazonECSTaskExecutionRolePolicy`.
2. **`aws_iam_role` task role** — usado por la app en runtime. Para hello-world está vacío; existe para que después agregues permisos (ej. `s3:GetObject` a un bucket).
3. **`aws_cloudwatch_log_group`** — `/ecs/hello-api`, retention 7 días.
4. **`aws_ecs_task_definition`** — modo `awsvpc`, 1 container `hello-api`, port 8080, log driver `awslogs`, healthcheck.
5. **`aws_ecs_service`** — `desired_count=1`, network config con SG (de la Fase 6) y privadas, capacity provider strategy del cluster.
6. (En Fase 8 se agrega el ALB y el `load_balancer` block del service.)

### 7.2 Skeleton de `infra/aws/40-app/main.tf`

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

### Validación (sin ALB)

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

### Commit

```
feat(app): hello-api ecs service with cloudwatch logs
```

---

## 10. Fase 8 — Exposición pública con ALB

**Objetivo:** que `curl http://<dns-del-alb>/healthz` funcione desde Internet.

### 8.1 Anatomía

Recursos a agregar al stack `40-app`:

1. **`aws_security_group` del ALB** — ingress 80 desde `0.0.0.0/0` (o tu IP/32 si quieres restringir), egress all.
2. **Regla de ingress en el SG de la EC2** — permitir 8080 desde el SG del ALB.
3. **`aws_lb`** — ALB en las subnets públicas.
4. **`aws_lb_target_group`** — `target_type=ip` (necesario con awsvpc), health check en `/healthz`.
5. **`aws_lb_listener`** — port 80, HTTP, forward al target group.
6. **Modificación del `aws_ecs_service`** — agregar el bloque `load_balancer { ... }` y `depends_on` del listener.

### 8.2 Diff del stack `40-app`

Agrega al final de `main.tf`:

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

Y modifica `aws_ecs_service.app`:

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

### 8.3 Validación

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

### 8.4 Arquitectura resultante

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

### Commit

```
feat(infra): expose hello-api via aws alb
```

---

## 11. Apéndices

### A. Comandos diarios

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

### B. Destroy AWS (NO te olvides)

**Recomendado:** usa el script del repo para destruir en orden, vaciar ECR y revisar ENIs antes de bajar la VPC.

```bash
# Opción recomendada (automatizada)
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh

# Incluir también 00-bootstrap (borra bucket/state del lab)
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh --with-bootstrap

# Solo validar ENIs huérfanos (sin destroy)
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh --only-recovery
```

**Alternativa manual (si no usas script):** el orden importa. El ALB tiene ENIs en la VPC; si destruyes la VPC primero, el destroy puede quedarse colgado.

```bash
cd infra/aws/40-app && terraform destroy -auto-approve && cd -
cd infra/aws/30-ecs && terraform destroy -auto-approve && cd -
cd infra/aws/20-ecr && terraform destroy -auto-approve && cd -
cd infra/aws/10-network && terraform destroy -auto-approve && cd -
# 00-bootstrap se puede dejar para reutilizar el backend remoto
```

### C. Troubleshooting frecuente

| Síntoma | Causa probable | Fix |
|---|---|---|
| Task `STOPPED` con `CannotPullContainerError` | EC2 no puede hacer pull desde ECR | Verificar (a) que existe NAT y la EC2 está en privada con ruta al NAT, (b) que el execution role tiene `AmazonECSTaskExecutionRolePolicy`, (c) que el repo y el tag existen (`aws ecr describe-images`) |
| Task `STOPPED` con `exec format error` en logs | Imagen ARM64 corriendo en t3.micro (amd64) | Re-build con `docker-buildx build --platform linux/amd64 --push` |
| `desired_count=1, running_count=0` indefinido | ASG no tiene capacidad o la EC2 no se registró al cluster | `aws ecs list-container-instances --cluster ecs-lab` debe devolver ≥1; sino ver `/var/log/ecs/ecs-agent.log` por SSM |
| Service `RESOURCE:ENI` en eventos | t3.micro topa en 1 task awsvpc por ENI disponible. Si el deployment quiere 1 nuevo + 1 viejo simultáneo (rolling), necesita 2 ENIs y solo hay 1 free | Bajar `deployment_minimum_healthy_percent` a `0` durante el deploy o subir a t3.small |
| ALB target `unhealthy` | Health check falla. App no levantó, SG bloquea, o path equivocado | (1) `aws logs tail /ecs/hello-api`, (2) verificar SG rule del paso 8.2 punto 2, (3) `health_check.path = "/healthz"` |
| `terraform destroy` cuelga en VPC | ALB o ENIs de tasks aún existen | Destruir en el orden del Apéndice B; si ya está colgado, borrar el ALB manualmente desde la consola y reintentar |
| `aws ssm start-session` falla con `TargetNotConnected` | El SSM agent no está corriendo o falta IAM | (1) Esperar 2 min después del boot, (2) verificar `AmazonSSMManagedInstanceCore` en el role, (3) verificar que la EC2 puede llegar a `ssm.us-east-1.amazonaws.com` (NAT activo) |

### D. Checklist por fase

- [ ] Fase 0: Colima + buildx ok, `docker-buildx ls` lista plataformas amd64+arm64
- [ ] Fase 1: `pytest` pasa; imagen amd64 verificada con `docker inspect`
- [ ] Fase 2: 3 endpoints responden 200 desde `docker run` local
- [ ] Fase 3: bucket S3 con versioning enabled existe
- [ ] Fase 4: VPC + 1 NAT + Gateway endpoint S3
- [ ] Fase 5: imagen `0.1.0` en ECR como `linux/amd64`
- [ ] Fase 6: `aws ecs list-container-instances --cluster ecs-lab` devuelve 1 ARN; SSM funciona
- [ ] Fase 7: `aws logs tail /ecs/hello-api` muestra logs de la app; curl interno desde la EC2 a la IP del task devuelve `{"ok":true}`
- [ ] Fase 8: `curl http://$ALB/healthz` desde Internet devuelve `{"ok":true}`

### E. Referencias

- ECS docs: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/Welcome.html
- ECS-Optimized AL2023 AMI: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/al2023ami.html
- Capacity Providers: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/cluster-capacity-providers.html
- awsvpc network mode: https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-networking-awsvpc.html
- ENI limits por instance type: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-eni.html#AvailableIpPerENI
- terraform-aws-vpc: https://github.com/terraform-aws-modules/terraform-aws-vpc
- AWS Free Tier: https://aws.amazon.com/free/
- FastAPI: https://fastapi.tiangolo.com

### F. Costos aproximados (us-east-1)

| Recurso | USD/mes (24×7) | Free Tier 12mo |
|---|---|---|
| ECS cluster | $0 | sí (siempre gratis) |
| 1× t3.micro | ~$8 | **$0** (750 hrs/mes) |
| EBS root 30 GB gp3 | ~$2.40 | $0 hasta 30 GB |
| NAT Gateway (single) | ~$32 | NO |
| ↳ alternativa: fck-nat (`t4g.nano`) | ~$5 | NO |
| Gateway endpoint S3 | $0 | siempre gratis |
| ECR (~500 MB) | ~$0.05 | $0 hasta 500 MB |
| ALB | ~$18 | **$0** (750 hrs/mes + 15 LCU) |
| CloudWatch Logs (~1 GB) | ~$0.50 | $0 hasta 5 GB ingest + 5 GB store |
| Data Transfer Out (<10 GB) | ~$1 | $0 hasta 100 GB/mes |
| **24/7 con NAT (Free Tier estricto)** | **~$36** | NAT es el único cargo material |
| **24/7 con fck-nat** | **~$9** | |
| **Sesiones cortas (apply → estudio → destroy)** | **~$3-5** | |

**Conclusión Free Tier:** la única pieza que te saca del Free Tier real es el **NAT Gateway** (~$32/mes). Si haces `terraform destroy` cuando no estudias, el costo real cae a ~$3-5/mes. Si quieres Free Tier estricto 24×7 sin destruir, reemplaza el NAT por fck-nat (~$5/mes) o reorganiza la VPC para que la EC2 viva en públicas (cero NAT, a costa de exponer el host directamente).

---

**Última nota:** cada fase es un PR cerrado. No te saltes fases. Cuando dudes, `terraform destroy` y vuelve a empezar — eso es exactamente lo que quieres practicar.
