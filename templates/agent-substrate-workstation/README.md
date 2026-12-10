---
name: Agent Substrate Workstation
description: Provision a Coder workstation backed by an Agent Substrate Actor (gVisor sandbox with memory/rootfs snapshot suspend & resume).
tags: [kubernetes, agent-substrate, gvisor, sandbox]
---

# Agent Substrate Workstation Template

This Coder template bridges Terraform workspace lifecycle events to **Agent Substrate** (`ateapi`) using `kubectl-ate`:

| Coder Action | Terraform Resource | Agent Substrate Operation |
|---|---|---|
| **Create** | `terraform_data.actor` | Creates immutable `ActorTemplate`, `Actor`, and `EgressPolicy` |
| **Start** | `terraform_data.actor_running` | Calls `kubectl-ate resume actor` and waits for `ACTOR_STATE_RUNNING` |
| **Stop** | `terraform_data.actor_running` (destroy) | Calls `kubectl-ate suspend actor --mode=sync` (checkpoints RAM + `/home/coder`) |
| **Delete** | `terraform_data.actor` (destroy) | Suspends, deletes `Actor`, and deletes `ActorTemplate` |

## Parameters

- **CPU (millicores)**: Sandbox CPU limit (`500`, `1000`, `2000`).
- **Memory (MiB)**: Sandbox memory limit (`512`, `1024`, `1536`).
- **Allowed HTTPS Egress Hosts**: Comma-separated hostnames permitted on port `443` via `atenet-egress` (all other outbound traffic is blocked by default).

## Required Variables

- `workstation_image`: Container image reference pinned by `@sha256:` digest (passed automatically by `scripts/push-template.sh`).
