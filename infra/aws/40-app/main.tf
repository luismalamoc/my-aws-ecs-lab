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
variable "image_tag" {
  type    = string
  default = "0.1.0"
}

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
  image = "${data.aws_caller_identity.me.account_id}.dkr.ecr.${data.aws_region.current.region}.amazonaws.com/hello-api:${var.image_tag}"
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
          awslogs-region        = data.aws_region.current.region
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

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "app"
    container_port   = 8080
  }

  depends_on = [aws_lb_listener.http]
}

output "log_group" { value = aws_cloudwatch_log_group.app.name }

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