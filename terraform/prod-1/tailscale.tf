# ============================================================================
# Tailscale — tailnet policy + the Kubernetes operator's credentials, as code.
# ============================================================================
#
# NOT KEEP-IN-SYNC with stage-1 (deliberate). The tailnet is a single global
# entity — one ACL, one operator — so it's managed once, here in prod-1, the
# workspace that owns the adanalife-minipc cluster. stage-1 has no tailscale.tf.
#
# Credential flow mirrors the cloudflare provider (see secrets.tf): the
# provider's own bootstrap credential lives in an SSM parameter, populated
# out-of-band; everything else (the operator OAuth client, the node auth key)
# is TF-owned and written back into SSM for ESO / the machine-config patch to
# consume.
#
# ── Bootstrap credential = a user API access token (NOT an OAuth client) ─────
# An OAuth client can't be the provider credential here: the admin console
# forces a *tag* on the auth_keys scope, and a tagged OAuth client then can't
# mint the operator's client under a different tag (tag:k8s-operator). A user
# API access token acts with your admin identity, so it can write the ACL,
# create the operator OAuth client (any tag), and mint the node key with no tag
# gymnastics. ⚠️ Tailscale API tokens expire (90 days) — when it lapses,
# regenerate + re-`put-parameter` (the provider can't auth until you do).
# Future hardening: revisit an OAuth-client provider cred once the tag model is
# proven, to escape the 90-day token treadmill.
#
# ── Two-phase first apply ────────────────────────────────────────────────────
#   1. Create just the bootstrap parameter (provider can't auth yet):
#        task tf:prod:apply -- -target=aws_ssm_parameter.tailscale_api_key
#   2. Generate a Tailscale API access token (admin console → Settings → Keys →
#      Generate access token) and store it:
#        aws-vault exec adanalife-prod -- aws ssm put-parameter \
#          --name /prod-1/tailscale-api-key --type SecureString \
#          --overwrite --value '<tskey-api-...>'
#   3. Full apply — the provider authenticates and the ACL + operator client +
#      node key all land:
#        task tf:prod:apply

# --- Provider bootstrap credential (SSM, out-of-band populated) --------------

resource "aws_ssm_parameter" "tailscale_api_key" {
  name        = "/prod-1/tailscale-api-key"
  description = "Tailscale API access token for the tailscale Terraform provider."
  type        = "SecureString"
  value       = jsonencode({ placeholder = "set via aws ssm put-parameter" })

  lifecycle {
    ignore_changes = [value]
  }
}

data "aws_ssm_parameter" "tailscale_api_key" {
  name = aws_ssm_parameter.tailscale_api_key.name
}

provider "tailscale" {
  api_key = data.aws_ssm_parameter.tailscale_api_key.value
  # tailnet omitted → defaults to the tailnet owning the credential.
}

# --- Tailnet policy (ACL) ----------------------------------------------------

resource "tailscale_acl" "this" {
  # This resource was never `terraform import`ed, so the provider would
  # otherwise refuse to manage a non-empty policy. Setting this true declares
  # THIS file the single source of truth — edits made in the admin console are
  # reverted on the next apply.
  overwrite_existing_content = true

  acl = <<-EOT
  {
      // ───────────────────────────────────────────────────────────────────
      // adanalife tailnet policy — MANAGED BY TERRAFORM
      // (infra/terraform/prod-1/tailscale.tf). Do NOT edit in the admin
      // console; changes there are overwritten on the next `terraform apply`.
      // ───────────────────────────────────────────────────────────────────

      // Tags which can be applied to devices, and who can assign them.
      "tagOwners": {
          // The cluster node (Talos subnet router) wears tag:k8s. Two owners:
          //   • autogroup:admin — so the node auth key (minted by TF below /
          //     the console) can be created carrying tag:k8s.
          //   • tag:k8s-operator — so the in-cluster operator can register the
          //     apiserver-proxy + per-Service proxy devices it creates with
          //     tag:k8s (the canonical operator pattern owns tag:k8s by
          //     tag:k8s-operator; we keep admin too so the node still works).
          //     This ownership also covers the Tailscale Services the operator
          //     mints for HA ingress: they carry the operator's proxy tags
          //     (proxyConfig.defaultTags = tag:k8s), so no separate tag is
          //     needed for them.
          "tag:k8s":          ["autogroup:admin", "tag:k8s-operator"],

          // Identity of the Tailscale Kubernetes operator and its OAuth client.
          // Admin-owned so TF (via the bootstrap credential) can mint the
          // operator OAuth client tagged tag:k8s-operator.
          "tag:k8s-operator": ["autogroup:admin"],
      },

      // Auto-approve the home LAN subnet (+ exit-node duty) advertised by the
      // cluster node, so it survives every wipe/re-register with no manual
      // clicks. Operator proxies wear tag:k8s too but advertise no routes, so
      // this only ever matches the subnet-router node itself.
      // This must match TS_ROUTES in talos/adanalife-minipc/tailscale.patch.sops.yaml
      // — the node's current-location LAN subnet (Maine/tallman). On a move,
      // update both to the new subnet (Texas/shadyglen was 192.168.1.0/24).
      "autoApprovers": {
          "routes": {
              "192.168.40.0/24": ["tag:k8s"],
          },
          "exitNode": ["tag:k8s"],

          // Auto-approve the Tailscale Services advertised by the shared HA
          // ingress fleet. The operator mints one Service per Ingress
          // annotated `tailscale.com/proxy-group: ingress-proxies`, tagged
          // tag:k8s; the ProxyGroup replicas that front it are tag:k8s too.
          // Keyed by the Service's tag rather than its name, so each opted-in
          // Ingress is approved without a per-Service admin-console click.
          "services": {
              "tag:k8s": ["tag:k8s"],
          },
      },

      // Grants govern access. Default allow-all — fine for a single-user
      // personal tailnet (every device is yours). Revisit if another person or
      // an untrusted identity ever joins the tailnet.
      "grants": [
          {"src": ["*"], "dst": ["*"], "ip": ["*"]},

          // Kubernetes API-server proxy (auth mode). Lets admins reach the
          // operator's apiserver proxy (tag:k8s-operator) as cluster-admin by
          // impersonating the built-in system:masters group — no client cert,
          // RBAC lives here in the ACL. `tailscale configure kubeconfig
          // tailscale-operator` then works from any tailnet device. Narrow src
          // / impersonate.groups if a non-admin ever needs scoped access.
          {
              "src": ["autogroup:admin"],
              "dst": ["tag:k8s-operator"],
              "app": {
                  "tailscale.com/cap/kubernetes": [
                      {"impersonate": {"groups": ["system:masters"]}},
                  ],
              },
          },
      ],

      // Tailscale SSH. Won't touch the Talos node (it runs no SSH daemon — the
      // only way in is the Talos API over :50000), but it's handy/harmless for
      // your other devices: "check" forces a re-auth prompt before an SSH
      // session to one of your own machines.
      "ssh": [
          {
              "action": "check",
              "src":    ["autogroup:member"],
              "dst":    ["autogroup:self"],
              "users":  ["autogroup:nonroot", "root"],
          },
      ],
  }
  EOT
}

# --- Kubernetes operator OAuth client ----------------------------------------

# Minted by TF; the operator authenticates with these to register itself, the
# apiserver-proxy, and per-Service proxy devices on the tailnet. depends_on the
# ACL so tag:k8s-operator exists before the client tries to claim it.
resource "tailscale_oauth_client" "operator" {
  description = "Tailscale K8s operator adanalife-minipc"
  # devices:core (register proxy devices) + auth_keys (mint their join keys) +
  # services (create and own a Tailscale Service per HA-ingress Ingress, which
  # is how one ProxyGroup fleet fronts many Ingresses). The tags below satisfy
  # the "auth_keys scope needs a tag" requirement.
  scopes = ["devices:core", "auth_keys", "services"]
  tags   = ["tag:k8s-operator"]

  depends_on = [tailscale_acl.this]

  lifecycle {
    # Recreating the client mints a new secret; the operator cannot reach the tailnet until it is redeployed.
    prevent_destroy = true
  }
}

# Operator creds → SSM (TF owns the value). ESO materializes these into the
# `operator-oauth` Secret in the `tailscale` namespace (keys client_id /
# client_secret) for the helm chart to consume.
resource "aws_ssm_parameter" "tailscale_operator_oauth" {
  name        = "/k8s/tailscale/operator-oauth"
  description = "Tailscale K8s operator OAuth client credentials. Consumed by the operator via ESO."
  type        = "SecureString"
  value = jsonencode({
    client_id     = tailscale_oauth_client.operator.id
    client_secret = tailscale_oauth_client.operator.key
  })
}

# --- Node join key -----------------------------------------------------------

# Reusable, pre-authorized key the Talos node uses to join the tailnet on each
# (re)install.
#
# ⚠️ The node reads this from its SOPS-sealed machine config
#    (talos/adanalife-minipc/tailscale.patch.sops.yaml → ExtensionServiceConfig
#    TS_AUTHKEY), NOT via ESO — k8s/ESO don't exist yet at node-join time. So
#    after TF mints or rotates this key you must re-seal the new value into
#    that patch (`task talos:minipc:secrets:encrypt`) and commit.
# ⚠️ Auth keys expire (90 days max). Once expired the provider reads the key as
#    invalid and the next apply replaces it (reusable keys recreate by default),
#    so rotation is just an apply followed by the re-seal above. The key must be
#    valid AT wipe time; a node already joined is unaffected by rotation.
resource "tailscale_tailnet_key" "node" {
  reusable      = true
  ephemeral     = false
  preauthorized = true
  expiry        = 7776000 # 90 days (the max)
  tags          = ["tag:k8s"]
  description   = "adanalife-minipc Talos node join key"

  depends_on = [tailscale_acl.this]
}

resource "aws_ssm_parameter" "tailscale_node_authkey" {
  name        = "/prod-1/tailscale-node-authkey"
  description = "Reusable tag:k8s auth key for the adanalife-minipc Talos node. Re-sealed into the SOPS machine-config patch (not consumed via ESO)."
  type        = "SecureString"
  value       = tailscale_tailnet_key.node.key
}

# The apply that replaces the join key says so in "Changes to Outputs", with the
# step that has to follow it: the sealed patch keeps the old key until re-sealed.
output "tailscale_node_key_reseal" {
  description = "Changes only when the Talos node's join key is replaced; the value names the re-seal that must follow."
  value       = "join key valid until ${tailscale_tailnet_key.node.expires_at}. If this line changed, the sealed machine-config patch holds the old key: pull the new one from SSM into talos/adanalife-minipc/tailscale.patch.yaml, then `task talos:minipc:secrets:encrypt` and commit."
}

# CI read/lifecycle on all three parameters rides the account-wide SSM
# statements in secrets.tf's ci_terraform_secrets_read — no per-file grant
# needed (the SM-era inline policy this file carried is gone with SM).
