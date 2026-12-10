terraform {
  required_version = ">= 1.5.0"

  required_providers {
    coder = {
      source  = "coder/coder"
      version = "~> 2.0"
    }
  }
}

provider "coder" {}

variable "ate_endpoint" {
  type        = string
  description = "Agent Substrate ate-api-server gRPC endpoint reachable from Coder provisioners."
  default     = "api.ate-system.svc:443"
}

variable "ate_token_file" {
  type        = string
  description = "Path to the projected ServiceAccount token for ate-api-server authentication."
  default     = "/var/run/ate/token"
}

variable "atespace" {
  type        = string
  description = "Agent Substrate atespace where workstation Actors are created."
  default     = "coder-workspaces"
}

variable "coder_internal_url" {
  type        = string
  description = "In-cluster Coder TLS URL that workstation Actors reach via Substrate tlsPassthrough."
  default     = "https://coder.coder.svc.cluster.local:3443"
}

variable "workstation_image" {
  type        = string
  description = "Workstation container image pinned by @sha256: digest (required by Agent Substrate)."

  validation {
    condition     = can(regex("@sha256:[a-f0-9]{64}$", var.workstation_image))
    error_message = "workstation_image must include a valid @sha256:<64-hex> digest."
  }
}

data "coder_parameter" "cpu_millicores" {
  name         = "cpu_millicores"
  display_name = "CPU (millicores)"
  description  = "CPU limit baked into the immutable Agent Substrate ActorTemplate."
  type         = "number"
  default      = "1000"
  mutable      = false

  option {
    name  = "0.5 vCPU (500m)"
    value = "500"
  }
  option {
    name  = "1.0 vCPU (1000m)"
    value = "1000"
  }
  option {
    name  = "2.0 vCPU (2000m)"
    value = "2000"
  }
}

data "coder_parameter" "memory_mib" {
  name         = "memory_mib"
  display_name = "Memory (MiB)"
  description  = "Memory limit baked into the immutable Agent Substrate ActorTemplate."
  type         = "number"
  default      = "1024"
  mutable      = false

  option {
    name  = "512 MiB"
    value = "512"
  }
  option {
    name  = "1024 MiB (1 GiB)"
    value = "1024"
  }
  option {
    name  = "1536 MiB (1.5 GiB)"
    value = "1536"
  }
}

data "coder_parameter" "allowed_egress_hosts" {
  name         = "allowed_egress_hosts"
  display_name = "Allowed HTTPS Egress Hosts"
  description  = "Comma-separated HTTPS hostnames (port 443) allowed by Substrate's EgressPolicy."
  type         = "string"
  default      = "github.com,*.github.com,deb.debian.org,pypi.org"
  mutable      = false
}

data "coder_workspace" "me" {}
data "coder_workspace_owner" "me" {}
data "coder_provisioner" "me" {}

# Keep coder_agent outside start_count so its CODER_AGENT_TOKEN remains stable
# across Agent Substrate suspend/resume cycles.
resource "coder_agent" "main" {
  arch = data.coder_provisioner.me.arch
  os   = "linux"
  dir  = "/home/coder"

  env = {
    SSL_CERT_DIR   = "/run/ate/egress-trust-bundle/"
    SSL_CERT_FILE  = "/tmp/combined-ca-bundle.pem"
    CURL_CA_BUNDLE = "/tmp/combined-ca-bundle.pem"
  }

  startup_script = <<-EOT
    #!/usr/bin/env bash
    set -euo pipefail
    cat <<INFO
    === Agent Substrate Workstation ===
    Workspace : ${data.coder_workspace.me.name}
    Owner     : ${data.coder_workspace_owner.me.name}
    Actor     : ws-${replace(lower(data.coder_workspace.me.id), "-", "")}
    Atespace  : ${var.atespace}
    Sandbox   : gVisor (via Agent Substrate WorkerPool)
    Egress    : ${data.coder_parameter.allowed_egress_hosts.value}
    INFO
  EOT
}

locals {
  # Substrate recommends unique UUID-derived DNS-1123 names and avoiding reuse.
  actor_name          = "ws-${replace(lower(data.coder_workspace.me.id), "-", "")}"
  build_template_name = "${local.actor_name}-${substr(sha256(coder_agent.main.token), 0, 8)}"

  egress_host_list = [
    for host in split(",", data.coder_parameter.allowed_egress_hosts.value) :
    trimspace(host) if trimspace(host) != ""
  ]

  actor_template_yaml = yamlencode({
    metadata = {
      atespace = var.atespace
      name     = local.build_template_name
    }
    workerSelector = {
      matchLabels = {
        workload = "coder-workstation"
      }
    }
    containers = [
      {
        name  = "workstation"
        image = var.workstation_image
        env = [
          {
            name  = "CODER_AGENT_URL"
            value = var.coder_internal_url
          },
          {
            name  = "CODER_AGENT_TOKEN"
            value = coder_agent.main.token
          },
          {
            name  = "CODER_DERP_FORCE_WEBSOCKETS"
            value = "true"
          },
          {
            name  = "CODER_TAILNET_FORCE_NETWORK_UP"
            value = "true"
          },
          {
            name  = "CODER_WORKSPACE_NAME"
            value = data.coder_workspace.me.name
          },
          {
            name  = "CODER_CLIENT_TLS_CA_FILE"
            value = "/etc/coder/ca.crt"
          },
          {
            name  = "SSL_CERT_DIR"
            value = "/run/ate/egress-trust-bundle/"
          },
          {
            name  = "SSL_CERT_FILE"
            value = "/run/ate/egress-trust-bundle/trust-bundle.pem"
          },
          {
            name  = "CURL_CA_BUNDLE"
            value = "/run/ate/egress-trust-bundle/trust-bundle.pem"
          },
        ]
        wakeupProbe = {
          httpGet = {
            path = "/readyz"
            port = 80
          }
        }
        volumeMounts = [
          {
            name      = "home"
            mountPath = "/home/coder"
          },
          {
            name      = "system-info"
            mountPath = "/run/ate"
          },
        ]
      }
    ]
    volumes = [
      {
        name       = "home"
        durableDir = {}
      },
      {
        name = "system-info"
        systemInfo = {
          dataSources = [
            {
              trustBundle = {
                names = [
                  "egress-mitm.ate.dev",
                  "system-roots.ate.dev",
                ]
                path = "egress-trust-bundle/trust-bundle.pem"
              }
            }
          ]
        }
      },
    ]
    resources = {
      limits = {
        cpuMillicores = tonumber(data.coder_parameter.cpu_millicores.value)
        memoryBytes   = tonumber(data.coder_parameter.memory_mib.value) * 1048576
      }
    }
    snapshotConfig = {
      preferredFidelity = "SNAPSHOT_FIDELITY_MEMORY"
      goldenSnapshotConfig = {
        mode = "GOLDEN_SNAPSHOT_MODE_DISABLED"
      }
    }
  })

  egress_rules = concat(
    [
      {
        tlsPassthrough = {
          hostnames = ["coder.coder.svc.cluster.local"]
          ports = {
            numbers = [3443]
          }
        }
      }
    ],
    length(local.egress_host_list) > 0 ? [
      {
        https = {
          hostnames = local.egress_host_list
          ports = {
            numbers = [443]
          }
        }
      }
    ] : []
  )

  egress_policy_yaml = yamlencode({
    rules = local.egress_rules
  })
}

# Persistent Actor identity: created once on workspace creation, kept across
# Coder Stop/Start cycles, and deleted only when the workspace is deleted.
resource "terraform_data" "actor" {
  input = {
    endpoint           = var.ate_endpoint
    token_file         = var.ate_token_file
    atespace           = var.atespace
    actor_name         = local.actor_name
    template_name      = local.build_template_name
    template_yaml      = local.actor_template_yaml
    egress_policy_yaml = local.egress_policy_yaml
  }

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-euc"]
    environment = {
      ENDPOINT           = self.input.endpoint
      TOKEN_FILE         = self.input.token_file
      ATESPACE           = self.input.atespace
      ACTOR_NAME         = self.input.actor_name
      TEMPLATE_NAME      = self.input.template_name
      TEMPLATE_YAML      = self.input.template_yaml
      EGRESS_POLICY_YAML = self.input.egress_policy_yaml
    }
    command = <<-EOT
      printf '%s\n' "$TEMPLATE_YAML" | kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" create actor-template -f -
      kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" create actor "$ACTOR_NAME" -a "$ATESPACE" --template "$TEMPLATE_NAME"
      printf '%s\n' "$EGRESS_POLICY_YAML" | kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" create egress-policy "$ACTOR_NAME" -a "$ATESPACE" -f -
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/sh", "-euc"]
    environment = {
      ENDPOINT   = self.input.endpoint
      TOKEN_FILE = self.input.token_file
      ATESPACE   = self.input.atespace
      ACTOR_NAME = self.input.actor_name
    }
    command = <<-EOT
      kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" suspend actor "$ACTOR_NAME" -a "$ATESPACE" --mode=sync >/dev/null 2>&1 || true
      kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" delete actor "$ACTOR_NAME" -a "$ATESPACE" >/dev/null 2>&1 || true
      for tpl in $(kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" get actor-templates -a "$ATESPACE" 2>/dev/null | awk -v p="$ACTOR_NAME" 'NR>1 && ($2 == p || index($2, p "-") == 1) {print $2}'); do
        kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" delete actor-template "$tpl" -a "$ATESPACE" >/dev/null 2>&1 || true
      done
    EOT
  }
}

# Execution state: when Coder rotates CODER_AGENT_TOKEN across Stop/Start, creates
# a new ActorTemplate and repoints the suspended Actor via `update actor --template`
# (preserving /home/coder durableDir) before resuming onto a warm WorkerPool pod.
resource "terraform_data" "actor_running" {
  count      = data.coder_workspace.me.start_count
  depends_on = [terraform_data.actor]

  input = {
    endpoint      = var.ate_endpoint
    token_file    = var.ate_token_file
    atespace      = var.atespace
    actor_name    = local.actor_name
    template_name = local.build_template_name
    template_yaml = local.actor_template_yaml
  }

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-euc"]
    environment = {
      ENDPOINT      = self.input.endpoint
      TOKEN_FILE    = self.input.token_file
      ATESPACE      = self.input.atespace
      ACTOR_NAME    = self.input.actor_name
      TEMPLATE_NAME = self.input.template_name
      TEMPLATE_YAML = self.input.template_yaml
    }
    command = <<-EOT
      OLD_REF="$(kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" get actors -a "$ATESPACE" 2>/dev/null | awk -v a="$ACTOR_NAME" 'NR>1 && $2 == a {print $3}')"
      OLD_TPL="$${OLD_REF##*/}"
      if [ "$OLD_TPL" != "$TEMPLATE_NAME" ]; then
        printf '%s\n' "$TEMPLATE_YAML" | kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" create actor-template -f -
        kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" update actor "$ACTOR_NAME" -a "$ATESPACE" --template "$TEMPLATE_NAME"
        if [ -n "$OLD_TPL" ]; then
          kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" delete actor-template "$OLD_TPL" -a "$ATESPACE" >/dev/null 2>&1 || true
        fi
      fi
      kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" resume actor "$ACTOR_NAME" -a "$ATESPACE"
      i=0
      while [ "$i" -lt 60 ]; do
        if kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" get actors -a "$ATESPACE" 2>/dev/null | grep -E "(^|[[:space:]])$${ACTOR_NAME}[[:space:]].*ACTOR_STATE_RUNNING" >/dev/null; then
          exit 0
        fi
        i=$((i + 1))
        sleep 2
      done
      echo "Timed out waiting for actor $${ACTOR_NAME} to reach ACTOR_STATE_RUNNING:" >&2
      kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" get actors -a "$ATESPACE" >&2 || true
      exit 1
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/sh", "-euc"]
    environment = {
      ENDPOINT   = self.input.endpoint
      TOKEN_FILE = self.input.token_file
      ATESPACE   = self.input.atespace
      ACTOR_NAME = self.input.actor_name
    }
    command = <<-EOT
      if kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" get actor "$ACTOR_NAME" -a "$ATESPACE" >/dev/null 2>&1; then
        kubectl-ate --endpoint="$ENDPOINT" --token-file="$TOKEN_FILE" suspend actor "$ACTOR_NAME" -a "$ATESPACE" --mode=sync
      fi
    EOT
  }
}
