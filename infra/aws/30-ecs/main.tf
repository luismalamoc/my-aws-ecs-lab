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