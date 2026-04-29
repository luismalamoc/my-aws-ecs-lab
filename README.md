# my-aws-ecs-lab

Learning project: a Python FastAPI "hello world" API deployed on **AWS ECS on EC2** and exposed publicly through an **Application Load Balancer (ALB)**.

## What You Will Build

- A containerized FastAPI service with `/`, `/healthz`, and `/readyz`.
- An ECS cluster on EC2 (`t3.micro`) with Capacity Provider + Auto Scaling Group.
- A public ALB routing HTTP traffic to tasks running in private subnets.
- Infrastructure managed with Terraform in incremental phases.

## Project Structure

```text
my-aws-ecs-lab/
├── README.md
├── ROADMAP_ES.md
├── ROADMAP_EN.md
├── app/              # FastAPI app + Dockerfile + tests
├── infra/aws/        # Terraform stacks (bootstrap, network, ecr, ecs, app)
└── scripts/          # Utility scripts (including teardown)
```

## Step-by-Step Guide

The implementation guides are documented in:

- Spanish: [ROADMAP_ES.md](./ROADMAP_ES.md)
- English: [ROADMAP_EN.md](./ROADMAP_EN.md)

## Prerequisites

- macOS + Homebrew
- Docker runtime (Colima recommended in this project)
- Docker Buildx
- AWS CLI v2
- Terraform >= 1.10

## Quick Start

1. Build and test the app locally from `app/`.
2. Provision AWS infrastructure using Terraform stacks under `infra/aws/`.
3. Push the image to ECR.
4. Deploy ECS service and expose it with ALB.
5. Validate with:
   - `curl http://<alb-dns>/healthz`
   - `curl http://<alb-dns>/`

## Cost Notes

- ECS cluster itself is free.
- The main non-Free-Tier cost is typically the NAT Gateway.
- Use the teardown flow when not actively practicing to keep costs low.

## Cleanup

Use the teardown helper:

```bash
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh
```

To also destroy bootstrap/state resources:

```bash
AWS_PROFILE=personal AWS_REGION=us-east-1 ./scripts/teardown.sh --with-bootstrap
```

## License

[MIT](./LICENSE)
