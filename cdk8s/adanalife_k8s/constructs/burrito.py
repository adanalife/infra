"""Burrito trial config, authored in cdk8s. Synthesizes to dist/burrito.k8s.yaml
— a committed, golden-gated deploy unit the manual-sync `burrito-config` Argo
Application delivers after the Burrito install (the `burrito` HelmComponent in helm_platform.py,
Argo-delivered via platform-argo). Burrito is the controller; these are the
objects that tell it what to plan:

  * TerraformRepository `infra` — the infra repo over anonymous HTTPS (public,
    so no deploy key — same as the obs/playout Argo sources).
  * One TerraformLayer per remote-state workspace (LAYERS below): core,
    platform, stage-1, prod-1, prod-1-data. terraform/bootstrap is deliberately
    absent — its state is a file committed in the repo, and it pins
    `required_version ~> 0.13`, so there is nothing for a 1.x runner to plan.
  * One runner-creds ExternalSecret per layer, materialized from SM. core,
    platform and prod-1-data get a ReadOnlyAccess key and so cannot be applied
    from here at all; stage-1 and prod-1 get the admin `burrito-apply` key,
    which is what lets a TerraformRun with action=apply against them succeed.

    That boundary is coarser than it looks. overrideRunnerSpec is per-LAYER,
    not per-action, so an appliable layer runs its hourly drift PLAN as an
    administrator too — no arrangement plans read-only and applies with write
    access on one layer. That is why prod's irreplaceable resources live in
    their own workspace (terraform/prod-1-data): a layer whose credential is
    read-only, in the same account as prod-1. core, platform and prod-1-data
    are the workspaces whose apply path stays a workstation gesture, and
    stage-1/prod-1 are the ones where even a plan holds admin.
  * For stage-1/prod-1, a GCP credential-config ConfigMap + a projected
    ServiceAccount token: the google provider authenticates keyless by
    federating the cluster's own OIDC issuer (env-base/google.tf), so no GCP
    service account key exists.
  * an OIDC client-secret ExternalSecret for the server itself — the UI
    authenticates through Cloudflare Access (terraform/prod-1/burrito-oidc.tf),
    and this is the one auth setting the chart takes as an env var rather than
    a value.
  * tailscale Ingress — the UI at burrito-prod.<tailnet>.ts.net.
  * traefik Ingress — the same UI at burrito.prod.whereisdana.today, published
    by external-dns to the cluster's LAN endpoint, cert via the route53
    ClusterIssuer. Mirrors Argo's dual tailnet+LAN exposure (Burrito, like
    Argo, is a prod-level install governing the whole cluster's view, so it
    lives under the prod subdomain).

Each layer gets its own IAM user rather than sharing one, so a layer's blast
radius is its own workspace. The `platform` split is the load-bearing case: its
github provider reads the automation App's private key from SM, which every
other layer's user is explicitly denied (terraform/core/burrito.tf).

Credentials the providers need beyond AWS — cloudflare, grafana, tailscale —
are not seeded anywhere: those providers read their tokens from the env
account's Parameter Store, which ReadOnlyAccess already covers.

The whole trial is plan-only: remediationStrategy.autoApply stays false (also
Burrito's default) on every layer, pinned by tests/unit/test_burrito.py.

Burrito CRs (TerraformRepository/TerraformLayer) are emitted via ApiObject —
one-off objects, so (like the Argo CRs in argocd.py) typed imports aren't
worth it.
"""

from __future__ import annotations

import json
from dataclasses import dataclass

import cdk8s
import imports.k8s as k8s
from constructs import Construct

from adanalife_k8s.eso import CLUSTER_STORE, ESData, external_secret

BURRITO_API = "config.terraform.padok.cloud/v1alpha1"
# The tenant namespace (CRs + runner pods) — created by the chart, which reads
# it from k8s/burrito/values.yml. KEEP-IN-SYNC with the `tenants` entry there.
TENANT_NS = "burrito"
# The chart's own namespace (controller/server/datastore + the UI Service).
SYSTEM_NS = "burrito-system"
# The consoles that read the layers' drift verdict (tripbot-console's terraform
# panel): one console per env, both on this cluster, both watching the same
# cluster-wide Burrito. Namespace == env name, as everywhere else.
CONSOLE_ENVS = ("prod-1", "stage-1")
# The annotation that asks Burrito's layer controller for a plan now instead of
# at the next drift check — what its UI's sync button sets.
SYNC_NOW = "api.terraform.padok.cloud/sync-now"

# Created by the chart (the `tenants[].serviceAccounts` entry in values.yml).
# Named on every runner because the projected token below is what GCP
# federates — its subject is this ServiceAccount.
RUNNER_SA = "burrito-runner"
INFRA_HTTPS_URL = "https://github.com/adanalife/infra.git"
# KEEP-IN-SYNC with the repo-root .terraform-version.
TERRAFORM_VERSION = "1.15.2"
TAILNET_HOST = "burrito-prod"  # -> burrito-prod.<tailnet>.ts.net
# LAN-reachable UI host, external-dns-published — same shape as
# argocd.prod.whereisdana.today (see argocd.py _lan_ingress).
LAN_HOST = "burrito.prod.whereisdana.today"
# The S3 state backend declares no region; runners supply it like CI does.
AWS_REGION = "us-east-1"

# Audience the runner's projected token is minted for, and the only one the
# WIF providers accept. KEEP-IN-SYNC with local.burrito_token_audience in
# terraform/modules/env-base/google.tf.
# The server's OIDC client secret, the one auth setting the chart takes as an
# env var rather than a value (k8s/burrito/values.yml carries the rest). Name
# matches the chart's own documented example.
OIDC_SECRET = "burrito-oidc-client-secret"
OIDC_SECRET_SM_KEY = "/k8s/burrito/oidc-client-secret"

# The datastore's own S3 credential — see _datastore_s3_secret. One SM
# parameter holding a JSON object, terraform-owned
# (terraform/prod-1/burrito-datastore.tf), so each key is a property read.
DATASTORE_SECRET = "burrito-datastore-s3"
DATASTORE_SECRET_SM_KEY = "/k8s/burrito/datastore-s3-credentials"
DATASTORE_SECRET_KEYS = ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_REGION")

# Shared provider plugin cache, on the T5 UserVolume rather than the node's
# internal NVMe. /var is the Talos EPHEMERAL partition etcd fsyncs its
# write-ahead log to, and a sustained write burst there stalls etcd past its
# lease deadline, which restarts every leader-election client in the cluster
# at once. Every heavy write path on this node is kept off it for that reason
# — the ARC runner caches and job workspaces are the same move
# (k8s/arc/runners/values.yml, constructs/arc.py).
PLUGIN_CACHE_DIR = "/var/mnt/data/burrito-plugin-cache"
PLUGIN_CACHE_VOLUME = "plugin-cache"
# The runner image's own user: ghcr.io/padok-team/burrito declares
# `USER 65532:65532` and the runner pod sets no securityContext, so that is
# who has to own the cache directory.
RUNNER_UID = 65532
# Root-capable image for the chown init container — the runner image cannot
# chown its own mount. Same mirror the ARC workspace reaper runs.
CHOWN_IMAGE = "ghcr.io/adanalife/mirror/ubuntu:24.04"
# A plan shares the node with the live stream's OBS, so it gets a CPU ceiling
# like the ARC runners do (k8s/arc/runners/values.yml) rather than the app
# constructs' no-CPU-limit default. Sized from a week of plans across every
# layer: peak 0.6 core and 1.6Gi working set.
RUNNER_RESOURCES = {
    "requests": {"cpu": "100m", "memory": "512Mi"},
    "limits": {"cpu": "1", "memory": "3Gi"},
}
CHOWN_RESOURCES = {
    "requests": {"cpu": "10m", "memory": "16Mi"},
    "limits": {"cpu": "100m", "memory": "64Mi"},
}

GCP_TOKEN_AUDIENCE = "adanalife-burrito"
GCP_TOKEN_DIR = "/var/run/secrets/gcp"
GCP_CONFIG_DIR = "/etc/gcp"
GCP_CONFIG_FILE = "credential-config.json"


@dataclass(frozen=True)
class Layer:
    """A terraform workspace Burrito plans, and the credentials it needs.

    `sm_prefix` names the SM parameter pair holding the layer's AWS key —
    /k8s/burrito/<prefix>-access-key-id and -secret-access-key, seeded by hand
    into prod's Parameter Store (the account the cluster store reads) from the
    workspace's own `burrito_*` terraform outputs.

    `gcp_project`/`gcp_project_number` are set only for the workspaces carrying
    a google provider; they select the per-project WIF provider the runner
    trades its ServiceAccount token at.

    `appliable` swaps the read-only credential for the admin one, which is what
    lets a TerraformRun with action=apply succeed. It is not an apply-time-only
    switch: overrideRunnerSpec is per-layer, not per-action, so an appliable
    layer runs its hourly drift PLAN as an administrator too. That is the whole
    reason core, platform and prod-1-data are left alone — see the module
    docstring.
    """

    name: str
    path: str
    sm_prefix: str
    gcp_project: str | None = None
    gcp_project_number: str | None = None
    appliable: bool = False

    @property
    def secret_name(self) -> str:
        suffix = "-apply" if self.appliable else ""
        return f"burrito-aws-{self.sm_prefix}{suffix}"

    @property
    def sm_key_prefix(self) -> str:
        """Which SM parameter pair backs this layer's credential — the apply
        user's key when the layer can apply, the read-only user's otherwise."""
        return f"{self.sm_prefix}-apply" if self.appliable else self.sm_prefix

    @property
    def wif_audience(self) -> str:
        return (
            f"//iam.googleapis.com/projects/{self.gcp_project_number}"
            "/locations/global/workloadIdentityPools/minipc/providers/minipc"
        )

    @property
    def plan_service_account(self) -> str:
        return f"burrito-plan@{self.gcp_project}.iam.gserviceaccount.com"


LAYERS = (
    Layer(name="core", path="terraform/core", sm_prefix="core"),
    Layer(name="platform", path="terraform/platform", sm_prefix="platform"),
    Layer(
        name="stage-1",
        path="terraform/stage-1",
        sm_prefix="stage",
        gcp_project="tripbot-stage",
        gcp_project_number="574760983858",
        appliable=True,
    ),
    Layer(
        name="prod-1",
        path="terraform/prod-1",
        sm_prefix="prod",
        gcp_project="tripbot-prod",
        gcp_project_number="876608406330",
        appliable=True,
    ),
    # prod's irreplaceable resources, split out of prod-1 so they can sit behind
    # a plan-only credential. Same account as prod-1, so the same `prod` SM
    # prefix: without `appliable` that resolves to the account's read-only
    # `burrito` user (terraform/modules/env-base/burrito.tf), while prod-1's
    # runner reads the `prod-apply` pair. Never appliable, by design — see
    # terraform/prod-1-data/README.md.
    Layer(name="prod-1-data", path="terraform/prod-1-data", sm_prefix="prod"),
)


class Burrito(Construct):
    def __init__(self, scope: Construct, id: str = "burrito"):
        super().__init__(scope, id)
        self._repository()
        for layer in LAYERS:
            self._layer(layer)
            self._runner_external_secret(layer)
            if layer.gcp_project:
                self._gcp_credential_config(layer)
        self._oidc_client_secret()
        self._datastore_s3_secret()
        self._console_rbac()
        self._console_plan_only()
        self._ui_ingress()
        self._lan_ingress()

    def _repository(self):
        repo = cdk8s.ApiObject(
            self,
            "repository",
            api_version=BURRITO_API,
            kind="TerraformRepository",
            metadata={"name": "infra", "namespace": TENANT_NS},
        )
        repo.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec",
                {
                    "repository": {"url": INFRA_HTTPS_URL},
                    # terraform, not OpenTofu — propagates to every layer.
                    "terraform": {"enabled": True},
                },
            )
        )

    def _layer(self, layer: Layer):
        obj = cdk8s.ApiObject(
            self,
            f"layer-{layer.name}",
            api_version=BURRITO_API,
            kind="TerraformLayer",
            metadata={"name": layer.name, "namespace": TENANT_NS},
        )
        obj.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec",
                {
                    "path": layer.path,
                    "branch": "main",
                    "terraform": {"version": TERRAFORM_VERSION},
                    "repository": {"name": "infra", "namespace": TENANT_NS},
                    # False is Burrito's default; declared so the trial's
                    # safety property is explicit — plan and report drift,
                    # never apply.
                    "remediationStrategy": {"autoApply": False},
                    "overrideRunnerSpec": self._runner_spec(layer),
                },
            )
        )

    def _runner_spec(self, layer: Layer) -> dict:
        # Every run begins with `terraform init`. Without a cache that means
        # re-downloading the aws, google, cloudflare, tailscale and random
        # providers — most of a gigabyte — onto the pod's container
        # filesystem, once per plan, per layer, every hour. TF_PLUGIN_CACHE_DIR
        # points that at a directory on the T5 shared by every runner pod, so
        # a provider version is fetched once and linked thereafter.
        #
        # Terraform's docs say the plugin cache directory "is not guaranteed
        # to be concurrency safe" and that behavior under simultaneous `init`
        # calls is undefined. Safe here because the controller runs one runner
        # pod at a time cluster-wide (maxConcurrentRunnerPods in
        # k8s/burrito/values.yml), so no two layers ever init together —
        # raising that number means revisiting this.
        #
        # TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE is deliberately
        # absent. It exists for repos that do not keep .terraform.lock.hcl in
        # version control; every layer here commits one carrying `h1:` hashes,
        # which is exactly what lets terraform install from the cache and
        # still record a complete lock entry. `init -upgrade` is unaffected:
        # a version not in the cache is downloaded into it and reused next
        # run.
        cache_mount = {"name": PLUGIN_CACHE_VOLUME, "mountPath": PLUGIN_CACHE_DIR}
        spec = {
            "serviceAccountName": RUNNER_SA,
            "env": [
                {"name": "AWS_REGION", "value": AWS_REGION},
                {"name": "TF_PLUGIN_CACHE_DIR", "value": PLUGIN_CACHE_DIR},
            ],
            "envFrom": [{"secretRef": {"name": layer.secret_name}}],
            # The kubelet creates a hostPath directory root-owned, and the
            # runner runs as an unprivileged uid that cannot then write to it.
            # Hand it over before the runner starts. Non-recursive: everything
            # inside is created by the runner afterward. Same shape as the ARC
            # runners' chown-caches init container.
            "initContainers": [
                {
                    "name": "chown-plugin-cache",
                    "image": CHOWN_IMAGE,
                    "command": [
                        "chown",
                        f"{RUNNER_UID}:{RUNNER_UID}",
                        PLUGIN_CACHE_DIR,
                    ],
                    "securityContext": {"runAsUser": 0},
                    "volumeMounts": [cache_mount],
                    "resources": CHOWN_RESOURCES,
                }
            ],
            "resources": RUNNER_RESOURCES,
            "volumes": [
                {
                    "name": PLUGIN_CACHE_VOLUME,
                    "hostPath": {
                        "path": PLUGIN_CACHE_DIR,
                        "type": "DirectoryOrCreate",
                    },
                }
            ],
            "volumeMounts": [cache_mount],
        }
        if not layer.gcp_project:
            return spec

        # Keyless GCP: the kubelet mints a short-lived token for this pod's
        # ServiceAccount, the google client library trades it at STS for a
        # token impersonating the read-only burrito-plan SA. gcp_impersonate is
        # off for the same reason CI turns it off — the credential already IS
        # the delegated identity, so there is no second hop to make.
        spec["env"] += [
            {
                "name": "GOOGLE_APPLICATION_CREDENTIALS",
                "value": f"{GCP_CONFIG_DIR}/{GCP_CONFIG_FILE}",
            },
            {"name": "TF_VAR_gcp_impersonate", "value": "false"},
        ]
        spec["volumes"] += [
            {
                "name": "gcp-token",
                "projected": {
                    "sources": [
                        {
                            "serviceAccountToken": {
                                "audience": GCP_TOKEN_AUDIENCE,
                                "expirationSeconds": 3600,
                                "path": "token",
                            }
                        }
                    ]
                },
            },
            {
                "name": "gcp-credential-config",
                "configMap": {"name": self._config_map_name(layer)},
            },
        ]
        spec["volumeMounts"] += [
            {"name": "gcp-token", "mountPath": GCP_TOKEN_DIR, "readOnly": True},
            {
                "name": "gcp-credential-config",
                "mountPath": GCP_CONFIG_DIR,
                "readOnly": True,
            },
        ]
        return spec

    @staticmethod
    def _config_map_name(layer: Layer) -> str:
        return f"burrito-gcp-{layer.name}"

    def _gcp_credential_config(self, layer: Layer):
        # Google's external_account credential file: where to find the subject
        # token, which pool to exchange it at, and whose identity to assume.
        # Public config, no secret material — the token it points at is minted
        # per-pod by the kubelet.
        config = {
            "type": "external_account",
            "audience": layer.wif_audience,
            "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
            "token_url": "https://sts.googleapis.com/v1/token",
            "service_account_impersonation_url": (
                "https://iamcredentials.googleapis.com/v1/projects/-"
                f"/serviceAccounts/{layer.plan_service_account}:generateAccessToken"
            ),
            "credential_source": {
                "file": f"{GCP_TOKEN_DIR}/token",
                "format": {"type": "text"},
            },
        }
        k8s.KubeConfigMap(
            self,
            f"gcp-config-{layer.name}",
            metadata=k8s.ObjectMeta(
                name=self._config_map_name(layer), namespace=TENANT_NS
            ),
            data={GCP_CONFIG_FILE: json.dumps(config, indent=2)},
        )

    def _runner_external_secret(self, layer: Layer):
        # The runner's AWS credential (a ReadOnlyAccess IAM user), shaped as
        # the AWS_* env vars terraform reads. Same cluster-store pattern as the
        # Argo repo keys.
        external_secret(
            self,
            f"runner-secret-{layer.name}",
            name=layer.secret_name,
            namespace=TENANT_NS,
            store=CLUSTER_STORE,
            creation_policy="Owner",
            data=[
                ESData(
                    "AWS_ACCESS_KEY_ID",
                    f"/k8s/burrito/{layer.sm_key_prefix}-access-key-id",
                ),
                ESData(
                    "AWS_SECRET_ACCESS_KEY",
                    f"/k8s/burrito/{layer.sm_key_prefix}-secret-access-key",
                ),
            ],
        )

    def _oidc_client_secret(self):
        # Lives in the chart's namespace, not the tenant one: this is the
        # server's login, not a runner credential. Terraform owns the value
        # (terraform/prod-1/burrito-oidc.tf creates the Access application and
        # writes its secret straight to SM), so there is nothing to seed by
        # hand and rotation is an apply.
        #
        # The key IS the env var name — the chart mounts this Secret with
        # envFrom, so BURRITO_SERVER_OIDC_CLIENTSECRET is what reaches the
        # process.
        external_secret(
            self,
            "oidc-client-secret",
            name=OIDC_SECRET,
            namespace=SYSTEM_NS,
            store=CLUSTER_STORE,
            creation_policy="Owner",
            data=[ESData("BURRITO_SERVER_OIDC_CLIENTSECRET", OIDC_SECRET_SM_KEY)],
        )

    def _datastore_s3_secret(self):
        # The datastore's bucket credential, in the chart's namespace next to
        # the server's OIDC secret — infrastructure for the install, not a
        # per-layer grant. Without it the datastore falls back to the mock
        # in-memory store and apply cannot work at all: an apply replays the
        # reviewed plan's artifact bundle, and the mock backend has none to
        # serve.
        #
        # The keys ARE the env var names — the chart mounts this Secret with
        # envFrom (datastore.deployment.envFrom in k8s/burrito/values.yml), and
        # the AWS SDK reads them from the environment.
        external_secret(
            self,
            "datastore-s3-secret",
            name=DATASTORE_SECRET,
            namespace=SYSTEM_NS,
            store=CLUSTER_STORE,
            creation_policy="Owner",
            data=[
                ESData(key, DATASTORE_SECRET_SM_KEY, key)
                for key in DATASTORE_SECRET_KEYS
            ],
        )

    def _console_rbac(self):
        """A Role + RoleBinding in the tenant namespace letting each env's
        `tripbot-console` ServiceAccount list TerraformLayers — the console's
        terraform drift panel, which reports each layer's last plan and links
        out to here for the plan itself — and patch them, which is how its
        "plan all" asks for a fresh plan (the sync-now annotation, the same
        thing the UI's sync button sets). Layers-only. RBAC has no verb
        narrower than `patch`, and a patch to a layer's spec could turn on
        autoApply, so _console_plan_only() below refuses every console write
        but that one annotation. Mirrors the console's Argo grant (argocd.py
        _console_argo_rbac), which the console can no more self-grant than this
        one — both namespaces are infra's.
        """
        name = "tripbot-console-burrito"
        k8s.KubeRole(
            self,
            "console-role",
            metadata=k8s.ObjectMeta(name=name, namespace=TENANT_NS),
            rules=[
                k8s.PolicyRule(
                    api_groups=["config.terraform.padok.cloud"],
                    resources=["terraformlayers"],
                    verbs=["get", "list", "watch", "patch"],
                )
            ],
        )
        k8s.KubeRoleBinding(
            self,
            "console-rolebinding",
            metadata=k8s.ObjectMeta(name=name, namespace=TENANT_NS),
            role_ref=k8s.RoleRef(
                api_group="rbac.authorization.k8s.io", kind="Role", name=name
            ),
            subjects=[
                k8s.Subject(
                    kind="ServiceAccount", name="tripbot-console", namespace=env
                )
                for env in CONSOLE_ENVS
            ],
        )

    def _console_plan_only(self):
        """A ValidatingAdmissionPolicy confining the console's `patch` on
        TerraformLayers to the sync-now annotation. Anything else the console
        sends is refused: a change to the spec (autoApply, the path, the runner
        and its credential), to another annotation (the plan-run and
        branch-commit ones name the plan an apply replays), or to the labels,
        finalizers and owner references. It matches only the console's
        ServiceAccounts, so Argo, the controller and a workstation are
        untouched, and it fails closed: an expression that can't be evaluated
        refuses the console's write.
        """
        name = "tripbot-console-burrito-plan-only"
        # An absent map or list reads as an empty one, so a layer with no
        # annotations yet compares like any other.
        variables = [
            {
                "name": f"{when}_{field}",
                "expression": f"has({obj}.metadata.{field}) ? {obj}.metadata.{field} : {empty}",
            }
            for field, empty in (
                ("annotations", "{}"),
                ("labels", "{}"),
                ("finalizers", "[]"),
                ("ownerReferences", "[]"),
            )
            for when, obj in (("new", "object"), ("old", "oldObject"))
        ]
        validations = [
            {
                "expression": "object.spec == oldObject.spec",
                "message": "the console may not change a TerraformLayer's spec",
            },
            {
                "expression": (
                    f"variables.new_annotations.all(k, k == '{SYNC_NOW}' || "
                    "(k in variables.old_annotations && "
                    "variables.old_annotations[k] == variables.new_annotations[k])) && "
                    f"variables.old_annotations.all(k, k == '{SYNC_NOW}' || "
                    "k in variables.new_annotations)"
                ),
                "message": f"the console may set only the {SYNC_NOW} annotation",
            },
        ] + [
            {
                "expression": f"variables.new_{field} == variables.old_{field}",
                "message": f"the console may not change a TerraformLayer's {field}",
            }
            for field in ("labels", "finalizers", "ownerReferences")
        ]
        policy = cdk8s.ApiObject(
            self,
            "console-plan-only",
            api_version="admissionregistration.k8s.io/v1",
            kind="ValidatingAdmissionPolicy",
            metadata={"name": name},
        )
        policy.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec",
                {
                    "failurePolicy": "Fail",
                    "matchConstraints": {
                        "resourceRules": [
                            {
                                "apiGroups": [BURRITO_API.split("/")[0]],
                                "apiVersions": ["*"],
                                "operations": ["UPDATE"],
                                "resources": ["terraformlayers"],
                            }
                        ]
                    },
                    "matchConditions": [
                        {
                            "name": "from-the-console",
                            "expression": "request.userInfo.username in "
                            + json.dumps(
                                [
                                    f"system:serviceaccount:{env}:tripbot-console"
                                    for env in CONSOLE_ENVS
                                ]
                            ),
                        }
                    ],
                    "variables": variables,
                    "validations": validations,
                },
            )
        )
        binding = cdk8s.ApiObject(
            self,
            "console-plan-only-binding",
            api_version="admissionregistration.k8s.io/v1",
            kind="ValidatingAdmissionPolicyBinding",
            metadata={"name": name},
        )
        binding.add_json_patch(
            cdk8s.JsonPatch.add(
                "/spec", {"policyName": name, "validationActions": ["Deny"]}
            )
        )

    def _lan_ingress(self):
        # LAN-reachable UI at burrito.prod.whereisdana.today — the same shape
        # as Argo's traefik Ingress (argocd.py _lan_ingress): external-dns
        # publishes the record to the cluster's LAN endpoint; cert-manager
        # issues the cert via the cluster-scoped route53 issuer (burrito-system
        # has no namespaced Issuer). Reachable on-LAN directly, off-LAN via the
        # tailscale subnet route.
        k8s.KubeIngress(
            self,
            "lan-ingress",
            metadata=k8s.ObjectMeta(
                name="burrito-server-traefik",
                namespace=SYSTEM_NS,
                annotations={
                    "external-dns.alpha.kubernetes.io/hostname": LAN_HOST,
                    "cert-manager.io/cluster-issuer": "letsencrypt-route53",
                },
            ),
            spec=k8s.IngressSpec(
                ingress_class_name="traefik",
                tls=[
                    k8s.IngressTls(hosts=[LAN_HOST], secret_name="burrito-server-tls")
                ],
                rules=[
                    k8s.IngressRule(
                        host=LAN_HOST,
                        http=k8s.HttpIngressRuleValue(
                            paths=[
                                k8s.HttpIngressPath(
                                    path="/",
                                    path_type="Prefix",
                                    backend=k8s.IngressBackend(
                                        service=k8s.IngressServiceBackend(
                                            name="burrito-server",
                                            port=k8s.ServiceBackendPort(name="http"),
                                        )
                                    ),
                                )
                            ]
                        ),
                    )
                ],
            ),
        )

    def _ui_ingress(self):
        # TLS terminates at the tailnet edge; forwards to burrito-server:80.
        # Same shape as Argo's tailnet UI Ingress (argocd.py _ui_ingress).
        k8s.KubeIngress(
            self,
            "ui-ingress",
            metadata=k8s.ObjectMeta(
                name="burrito-server-tailscale",
                namespace=SYSTEM_NS,
                annotations={"tailscale.com/proxy-group": "ingress-proxies"},
            ),
            spec=k8s.IngressSpec(
                ingress_class_name="tailscale",
                default_backend=k8s.IngressBackend(
                    service=k8s.IngressServiceBackend(
                        name="burrito-server",
                        port=k8s.ServiceBackendPort(name="http"),
                    )
                ),
                tls=[k8s.IngressTls(hosts=[TAILNET_HOST])],
            ),
        )
