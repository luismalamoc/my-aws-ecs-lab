# 00-bootstrap

State remoto de Terraform: bucket S3 versionado con locking nativo de S3 (`use_lockfile = true`, GA en Terraform 1.10).

**Bootstrap propio de este lab.** El bucket se llama `tfstate-ecs-lab-<account>-us-east-1` y solo guarda el state de los stacks de este repo. No lo compartas con otros laboratorios: querés poder destruir el lab entero (incluido su state) sin tocar nada más.

Implementación: ver **Fase 3** en [`ROADMAP_ES.md`](../../../ROADMAP_ES.md) o [`ROADMAP_EN.md`](../../../ROADMAP_EN.md).
