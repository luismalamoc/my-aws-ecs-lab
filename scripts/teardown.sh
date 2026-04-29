#!/usr/bin/env bash
# Teardown completo del lab ECS:
#   1) Vacía el repo ECR (los `terraform destroy` fallan si quedan imágenes).
#   2) terraform destroy en orden inverso: 40-app -> 30-ecs -> 20-ecr -> 10-network.
#   3) Recovery: chequea ENIs huérfanos en la VPC antes de destruir 10-network.
#   4) (Opcional) destruye también 00-bootstrap con --with-bootstrap.
#
# Nota: el ALB lo administra terraform (stack 40-app), así que no perseguimos
# LBs huérfanos. El único riesgo de "stuck destroy" práctico son las ENIs de
# las tasks awsvpc que a veces tardan en liberarse — por eso el step de recovery.
#
# Uso:
#   AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh
#   ./scripts/teardown.sh --dry-run            # solo muestra qué haría
#   ./scripts/teardown.sh --skip-ecr-empty     # si ya sabes que el repo está vacío
#   ./scripts/teardown.sh --with-bootstrap     # destruye también 00-bootstrap (S3 state)
#   ./scripts/teardown.sh --only-recovery      # solo chequea ENIs huérfanos, sin terraform
#
# Requiere: aws cli, terraform, jq

set -euo pipefail

# ---------- args ----------
DRY_RUN=0
SKIP_ECR_EMPTY=0
WITH_BOOTSTRAP=0
ONLY_RECOVERY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)         DRY_RUN=1 ;;
    --skip-ecr-empty)  SKIP_ECR_EMPTY=1 ;;
    --with-bootstrap)  WITH_BOOTSTRAP=1 ;;
    --only-recovery)   ONLY_RECOVERY=1 ;;
    -h|--help)
      sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Argumento desconocido: $arg" >&2; exit 2 ;;
  esac
done

# ---------- config ----------
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP_DIR="$REPO_ROOT/infra/aws/00-bootstrap"
NETWORK_DIR="$REPO_ROOT/infra/aws/10-network"
ECR_DIR="$REPO_ROOT/infra/aws/20-ecr"
ECS_DIR="$REPO_ROOT/infra/aws/30-ecs"
APP_DIR="$REPO_ROOT/infra/aws/40-app"
BACKEND_HCL="$REPO_ROOT/infra/aws/backend.hcl"

AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION

ECR_REPO_NAME="${ECR_REPO_NAME:-hello-api}"
VPC_TAG_NAME="${VPC_TAG_NAME:-ecs-lab-vpc}"
TFSTATE_BUCKET=""

# ---------- helpers ----------
c_red()    { printf '\033[31m%s\033[0m\n' "$*"; }
c_green()  { printf '\033[32m%s\033[0m\n' "$*"; }
c_blue()   { printf '\033[34m%s\033[0m\n' "$*"; }
c_yellow() { printf '\033[33m%s\033[0m\n' "$*"; }

step() { echo; c_blue "==> $*"; }
warn() { c_yellow "WARN: $*"; }
die()  { c_red "ERROR: $*"; exit 1; }

run() {
  if [ "$DRY_RUN" = "1" ]; then
    c_yellow "[dry-run] $*"
  else
    eval "$@"
  fi
}

require() { command -v "$1" >/dev/null 2>&1 || die "falta comando: $1"; }

# ---------- preflight ----------
require aws
require terraform
require jq

aws sts get-caller-identity >/dev/null || die "AWS no autenticado (revisa AWS_PROFILE / SSO)"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
c_green "AWS profile=${AWS_PROFILE:-<default>} account=$ACCOUNT region=$AWS_REGION"

# Backend compartido (infra/aws/backend.hcl). Si existe, intentamos extraer bucket
# para poder pasar -var tfstate_bucket en stacks que lo requieran.
if [ -f "$BACKEND_HCL" ]; then
  TFSTATE_BUCKET="$(awk -F'"' '/^[[:space:]]*bucket[[:space:]]*=/ {print $2; exit}' "$BACKEND_HCL" || true)"
  [ -n "$TFSTATE_BUCKET" ] && c_green "Bucket de tfstate detectado: $TFSTATE_BUCKET"
else
  warn "No existe $BACKEND_HCL. Usaré init sin backend-config donde aplique."
fi

# Resolver VPC ID desde el state de 10-network (fallback: tag Name=ecs-lab-vpc).
VPC_ID=""
if [ -d "$NETWORK_DIR/.terraform" ]; then
  CANDIDATE="$(terraform -chdir="$NETWORK_DIR" output -raw vpc_id 2>/dev/null || true)"
  [[ "$CANDIDATE" =~ ^vpc-[a-f0-9]+$ ]] && VPC_ID="$CANDIDATE"
fi
if [ -z "$VPC_ID" ]; then
  CANDIDATE="$(aws ec2 describe-vpcs \
    --filters Name=tag:Name,Values="$VPC_TAG_NAME" \
    --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)"
  [[ "$CANDIDATE" =~ ^vpc-[a-f0-9]+$ ]] && VPC_ID="$CANDIDATE"
fi
if [ -n "$VPC_ID" ]; then
  c_green "VPC del lab: $VPC_ID"
else
  warn "No encontré la VPC del lab (¿ya destruida?). Solo voy a vaciar ECR + correr destroys."
fi

# ===========================================================================
# 1) Vaciar repo ECR (terraform destroy del 20-ecr falla si quedan imágenes
#    salvo que el repo tenga force_delete=true; lo hacemos a mano para no
#    depender de eso).
# ===========================================================================
if [ "$ONLY_RECOVERY" = "0" ] && [ "$SKIP_ECR_EMPTY" = "0" ]; then
  step "1) Vaciando repo ECR '$ECR_REPO_NAME' (si existe)"
  if aws ecr describe-repositories --repository-names "$ECR_REPO_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
    while true; do
      IMG_IDS="$(aws ecr list-images --repository-name "$ECR_REPO_NAME" --region "$AWS_REGION" \
        --query 'imageIds[*]' --output json)"
      COUNT="$(echo "$IMG_IDS" | jq 'length')"
      if [ "$COUNT" -eq 0 ]; then
        c_green "Repo ECR ya está vacío"
        break
      fi

      warn "Hay $COUNT imágenes en $ECR_REPO_NAME — borrándolas en lotes de 100"
      while IFS= read -r BATCH; do
        [ -z "$BATCH" ] && continue
        run "aws ecr batch-delete-image --region '$AWS_REGION' --repository-name '$ECR_REPO_NAME' --image-ids '$BATCH' >/dev/null"
      done < <(echo "$IMG_IDS" | jq -c 'def chunks(n): [range(0; length; n) as $i | .[$i:$i+n]]; chunks(100)[]')
    done
  else
    c_green "Repo ECR no existe (ya destruido o nunca creado)"
  fi
fi

# ===========================================================================
# 2) Recovery: chequear ENIs huérfanos en la VPC.
#    En ECS con awsvpc, cada task tiene su propia ENI. Si terraform destroy
#    de 40-app no drena bien, pueden quedar ENIs detached que bloquean el
#    destroy de 10-network.
# ===========================================================================
check_vpc_enis() {
  local label="$1"
  if [ -z "$VPC_ID" ]; then return 0; fi
  step "$label) Chequeando ENIs en $VPC_ID"
  if [ "$DRY_RUN" = "0" ]; then
    for i in $(seq 1 12); do
      N=$(aws ec2 describe-network-interfaces \
            --filters Name=vpc-id,Values="$VPC_ID" Name=status,Values=available \
            --query 'length(NetworkInterfaces)' --output text 2>/dev/null || echo 0)
      echo "  [$i/12] ENIs 'available' en la VPC: $N"
      if [ "$N" = "0" ]; then break; fi
      sleep 10
    done
    if [ "${N:-0}" != "0" ]; then
      warn "Quedan $N ENIs 'available' — detalle:"
      aws ec2 describe-network-interfaces \
        --filters Name=vpc-id,Values="$VPC_ID" Name=status,Values=available \
        --query 'NetworkInterfaces[].[NetworkInterfaceId,Description,RequesterId]' --output table || true
      warn "Si bloquean el destroy de 10-network, bórralas manualmente:"
      warn "  aws ec2 delete-network-interface --network-interface-id <eni-...>"
    fi
  fi
}

if [ "$ONLY_RECOVERY" = "1" ]; then
  check_vpc_enis "Recovery"
  c_green "Recovery completo. Saliendo (--only-recovery)."
  exit 0
fi

# ===========================================================================
# 3) Terraform destroy en orden inverso
# ===========================================================================
destroy_stack() {
  local dir="$1" label="$2"
  local init_cmd=""
  local destroy_cmd=""
  if [ ! -d "$dir" ]; then warn "no existe $dir, skip"; return 0; fi
  step "3.$label) terraform destroy en $dir"
  if [ ! -d "$dir/.terraform" ]; then
    if [ "$dir" != "$BOOTSTRAP_DIR" ] && [ -f "$BACKEND_HCL" ]; then
      init_cmd="terraform -chdir='$dir' init -backend-config='$BACKEND_HCL' -reconfigure"
    elif [ -f "$dir/backend.hcl" ]; then
      init_cmd="terraform -chdir='$dir' init -backend-config=backend.hcl -reconfigure"
    else
      init_cmd="terraform -chdir='$dir' init -reconfigure"
    fi
    run "$init_cmd"
  fi

  destroy_cmd="terraform -chdir='$dir' destroy -auto-approve"
  if [ -z "${TF_VAR_tfstate_bucket:-}" ] && [ -n "$TFSTATE_BUCKET" ] && [ ! -f "$dir/terraform.tfvars" ]; then
    if [ "$dir" = "$ECS_DIR" ] || [ "$dir" = "$APP_DIR" ]; then
      destroy_cmd="$destroy_cmd -var tfstate_bucket=$TFSTATE_BUCKET"
    fi
  fi
  run "$destroy_cmd"
}

destroy_stack "$APP_DIR"     "a 40-app"
destroy_stack "$ECS_DIR"     "b 30-ecs (~3-5 min: ASG + capacity provider)"
destroy_stack "$ECR_DIR"     "c 20-ecr"

# Antes de destruir la VPC, asegurate de que no queden ENIs colgadas.
check_vpc_enis "3.d pre-network"

destroy_stack "$NETWORK_DIR" "e 10-network (~2 min: NAT)"

# ===========================================================================
# 4) (Opcional) destruir 00-bootstrap.
#    El bucket de tfstate es propio de este lab, así que destruirlo es válido
#    si quieres un nuke completo. OJO: te quedas sin state de los stacks
#    anteriores (por eso lo hacemos al final, cuando ya no hay nada que apunte
#    a este bucket).
# ===========================================================================
if [ "$WITH_BOOTSTRAP" = "1" ]; then
  step "4) Destruyendo 00-bootstrap (bucket de tfstate)"
  if [ ! -d "$BOOTSTRAP_DIR" ]; then
    warn "no existe $BOOTSTRAP_DIR, skip"
  else
    # El bucket S3 tiene versioning enabled — terraform no puede borrarlo si
    # tiene objetos (ni siquiera con force_destroy si hay versiones). Lo vaciamos
    # nosotros antes.
    BUCKET_NAME=""
    if [ -d "$BOOTSTRAP_DIR/.terraform" ] || [ -f "$BOOTSTRAP_DIR/terraform.tfstate" ]; then
      BUCKET_NAME="$(terraform -chdir="$BOOTSTRAP_DIR" output -raw bucket 2>/dev/null || true)"
    fi
    if [ -z "$BUCKET_NAME" ]; then
      BUCKET_NAME="tfstate-ecs-lab-$ACCOUNT-us-east-1"
      warn "No pude leer el output 'bucket' del state — asumo $BUCKET_NAME"
    fi

    if aws s3api head-bucket --bucket "$BUCKET_NAME" 2>/dev/null; then
      warn "Vaciando $BUCKET_NAME (versiones + delete markers)"
      run "aws s3api delete-objects --bucket '$BUCKET_NAME' --delete \"\$(aws s3api list-object-versions --bucket '$BUCKET_NAME' --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}' --output json)\" >/dev/null 2>&1 || true"
      run "aws s3api delete-objects --bucket '$BUCKET_NAME' --delete \"\$(aws s3api list-object-versions --bucket '$BUCKET_NAME' --query '{Objects: DeleteMarkers[].{Key:Key,VersionId:VersionId}}' --output json)\" >/dev/null 2>&1 || true"
    else
      warn "Bucket $BUCKET_NAME no existe — sigo igual"
    fi

    run "terraform -chdir='$BOOTSTRAP_DIR' destroy -auto-approve"
  fi
fi

step "Listo."
if [ "$WITH_BOOTSTRAP" = "1" ]; then
  c_green "Teardown completo (incluyendo 00-bootstrap). Cuenta limpia."
else
  c_green "Teardown completo. 00-bootstrap intacto (bucket de tfstate de este lab)."
  c_green "Si quieres borrarlo también: ./scripts/teardown.sh --with-bootstrap"
fi
