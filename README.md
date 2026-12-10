# Coder Workstations on Agent Substrate (Local Demo)

An open-source proof-of-concept demonstrating **Coder** (`v2.38.11`) provisioning developer workstations as **Agent Substrate** (`v1.0.1`) Actors on a local `kind` cluster using the **gVisor** sandbox runtime (no KVM required, works on Apple Silicon / OrbStack).

## Architecture

```
+------------------------------------------------------------------------------+
| Local kind cluster (coder-substrate)                                         |
|                                                                              |
|  +----------------------------------+        gRPC (ateapi :443)              |
|  | Namespace: coder                 |  +----------------------------------+  |
|  |  Pod: coder (+ nginx TLS :3443)  |  | Namespace: ate-system            |  |
|  |  - Built-in Terraform            |--+-> ate-api-server                 |  |
|  |  - Bundled kubectl-ate           |  |   atenet-egress <--TLS/HTTPS-----+--+--+
|  |  - CODER_DERP_FORCE_             |  |   rustfs (snapshot store)        |  |  |
|  |    WEBSOCKETS=true               |  +----------------------------------+  |  |
|  +-------------^--------------------+                                        |  |
|                | WebSocket DERP over TLS (tlsPassthrough :3443)              |  |
|  +-------------+----------------------------------------------------------+  |  |
|  | Namespace: coder-workstations                                          |  |  |
|  |  WorkerPool: coder-workstation-pool (gvisor, 2 warm pods)              |  |  |
|  |   +-----------------------------------------------------------------+  |  |  |
|  |   | Actor: ws-<workspace-uuid>                                      |  |  |  |
|  |   |  - gVisor sandbox + /home/coder (durableDir)                    |--+--+--+
|  |   |  - EgressPolicy: tlsPassthrough coder.coder.svc.cluster.local   |  |  |
|  |   |                  :3443 + user-allowed HTTPS hosts (:443)        |  |  |
|  |   +-----------------------------------------------------------------+  |  |
|  +------------------------------------------------------------------------+  |
+------------------------------------------------------------------------------+
```

### How the Terraform Bridge Works

Agent Substrate does not provide a Terraform provider, and `Actor` / `ActorTemplate` resources are managed through its gRPC API (`ateapi`) rather than Kubernetes CRDs. The template in [templates/agent-substrate-workstation/main.tf](templates/agent-substrate-workstation/main.tf) bridges Coder to Substrate with `terraform_data` + `kubectl-ate`:

1. **Create (`terraform_data.actor`)**: Creates an immutable `ActorTemplate` (with `GOLDEN_SNAPSHOT_MODE_DISABLED` so each workspace keeps its own `CODER_AGENT_TOKEN`), creates the `Actor` in `coder-workspaces`, and applies an `EgressPolicy`.
2. **Start (`terraform_data.actor_running`)**: Calls `kubectl-ate resume actor` and polls until `ACTOR_STATE_RUNNING`.
3. **Stop (`terraform_data.actor_running` destroy)**: Calls `kubectl-ate suspend actor --mode=sync`, checkpointing memory and `/home/coder` (`durableDir`) to `rustfs` and freeing the worker pod slot.
4. **Delete (`terraform_data.actor` destroy)**: Suspends, deletes the `Actor`, and deletes the `ActorTemplate`.

### Key Integration Details Solved Here

- **TLS + Substrate `tlsPassthrough` (`:3443`) + `CODER_DERP_FORCE_WEBSOCKETS=true`**: Agent Substrate `v1.0.1`'s `atenet-egress` drops non-53 UDP and blocks WebSocket upgrades on inspected `http`/`https` rules (`403: WebSocket egress is not supported`), but supports `tlsPassthrough` to relay TLS by SNI without inspection. An `nginx` sidecar terminates TLS on port `3443` for Actors while keeping HTTP `:3000` for local `kubectl port-forward`.
- **`CODER_TAILNET_FORCE_NETWORK_UP=true` (`scripts/build-patched-coder-agent.sh`)**: Substrate's gVisor sandbox assigns `eth0` an IPv4 link-local address (`169.254.17.2`). Tailscale's `netmon` ignores link-local addresses (`v4=false v6=false`) and calls `magicsock: SetNetworkUp(false)`, preventing DERP probing. Coder's `tailnet/conn.go` already supports `ForceNetworkUp`, so `build-patched-coder-agent.sh` enables it via `CODER_TAILNET_FORCE_NETWORK_UP=true` when building the workstation's `coder` agent binary.
- **Agent Token Rotation Across Stop/Start (`kubectl-ate update actor --template`)**: Coder rotates `CODER_AGENT_TOKEN` on every workspace start build. Because Substrate `ActorTemplate`s are immutable, `terraform_data.actor_running` creates a token-hashed `ActorTemplate` and runs `kubectl-ate update actor --template` on the suspended Actor before resuming—preserving `/home/coder` (`durableDir`) while booting with the new token.
- **`@sha256:` Image Digest**: Substrate requires `ActorTemplate.containers[].image` to be pinned by digest. `scripts/up.sh` pushes the workstation image to `localhost:5001` and records its `@sha256:...` digest for `scripts/push-template.sh`.
- **Reconnect Loop in `entrypoint.sh`**: Because suspending an Actor closes active TCP/WebSocket sockets, the workstation entrypoint runs `coder agent` in a loop so it immediately reconnects when resumed.

## Prerequisites

- **Docker** (OrbStack or Docker Desktop)
- **Go** (`brew install go` — required by Agent Substrate's `cmd/ate-setup`)
- **kubectl**, **kind**, **git**, **curl**, **openssl**

## Quickstart

```bash
# 1. Stand up kind cluster, Agent Substrate v1.0.1, gVisor WorkerPool, and Coder
./scripts/up.sh

# 2. In a second terminal, port-forward the Coder UI
kubectl --context kind-coder-substrate -n coder port-forward svc/coder 3000:3000

# 3. Open http://localhost:3000 and create the initial admin account.
#    Then visit http://localhost:3000/cli-auth to copy your session token.

# 4. Push the Agent Substrate workstation template
export CODER_SESSION_TOKEN='<paste-token>'
./scripts/push-template.sh
```

Create a workspace from **`agent-substrate-workstation`** in the Coder UI and open a web terminal or SSH session once the agent connects.

### Automated End-to-End Test

Once `./scripts/up.sh` completes, you can run the full lifecycle test (admin bootstrap, template push, workspace creation, `coder ssh` inside gVisor, egress policy allow/deny checks, stop/suspend, start/resume persistence check, and cleanup) in one command:

```bash
./scripts/e2e-test.sh
```

## Hands-On Experiments

1. **Inspect Substrate Workers & Actors**:
   ```bash
   ./scripts/demo-inspect.sh
   ```
2. **Test Suspend/Resume Persistence**:
   Inside your Coder terminal, create a file in `/home/coder/persist.txt`. Click **Stop** in the Coder UI, run `./scripts/demo-inspect.sh` to see the Actor transition to `ACTOR_STATE_SUSPENDED` and release the worker slot, then click **Start** and verify `/home/coder/persist.txt` is intact.
3. **Verify Default-Deny Egress**:
   Inside the workspace, `curl -I https://github.com` succeeds (allowlisted by `allowed_egress_hosts`), while `curl -I https://example.com` fails DNS resolution / egress policy check.
4. **Observe the Lifecycle Friction**:
   While a Coder web terminal is open, manually suspend the Actor from the host:
   ```bash
   .bin/kubectl-ate --context kind-coder-substrate suspend actor <actor-name> -a coder-workspaces
   ```
   The open terminal immediately drops and Coder marks the workspace agent disconnected, illustrating why Substrate's automatic idle hibernation conflicts with persistent `coder_agent` connections unless tied explicitly to Coder Stop/Start.

## Teardown

```bash
./scripts/down.sh
```
