"""Burrito is a plan/drift-detect trial: no layer may auto-apply (applies stay
Dana-driven), every layer's credential comes from its own read-only
ExternalSecret, GCP auth stays keyless, and the OCI chart registry the platform
Application pulls from must be registered with Argo. See constructs/burrito.py.
"""

import json
from pathlib import Path

import yaml
from cdk8s import Testing as K8sTesting

from adanalife_k8s.charts import BurritoChart, PlatformArgoChart
from adanalife_k8s.constructs.burrito import (
    CONSOLE_ENVS,
    DATASTORE_SECRET,
    LAYERS,
    PLUGIN_CACHE_DIR,
    RUNNER_UID,
    TENANT_NS,
)


def _synth():
    app = K8sTesting.app()
    chart = BurritoChart(app, "burrito")
    return K8sTesting.synth(chart)


def _platform_synth():
    app = K8sTesting.app()
    chart = PlatformArgoChart(app, "platform-argo")
    return K8sTesting.synth(chart)


# The chart's own config, which carries the half of the auth setup that is
# values rather than Kubernetes objects.
VALUES = Path(__file__).parents[3] / "k8s" / "burrito" / "values.yml"
# The alloy-metrics values that decide which scraped families reach Grafana
# Cloud — the other half of making Burrito's own metrics alertable.
MONITORING_VALUES = (
    Path(__file__).parents[3] / "k8s" / "monitoring" / "prod-1" / "values.yml"
)


def _values():
    with VALUES.open() as f:
        return yaml.safe_load(f)


# The console's grant on the layers (Role + RoleBinding share the name).
ROLE = "tripbot-console-burrito"


def _kind(objs, kind):
    return [o for o in objs if o["kind"] == kind]


def test_layers_never_auto_apply():
    objs = _synth()
    layers = _kind(objs, "TerraformLayer")
    assert layers  # the trial ships at least the core layer
    for layer in layers:
        assert layer["spec"]["remediationStrategy"]["autoApply"] is False
    # the repository must not flip the default on for its layers either
    for repo in _kind(objs, "TerraformRepository"):
        assert not repo["spec"].get("remediationStrategy", {}).get("autoApply")


def test_runner_creds_come_from_the_external_secret():
    objs = _synth()
    secret_names = {
        es["spec"]["target"]["name"] for es in _kind(objs, "ExternalSecret")
    }
    for layer in _kind(objs, "TerraformLayer"):
        for ref in layer["spec"]["overrideRunnerSpec"]["envFrom"]:
            assert ref["secretRef"]["name"] in secret_names


def test_oci_chart_registry_is_registered():
    objs = _platform_synth()
    (burrito_app,) = [
        o
        for o in _kind(objs, "Application")
        if o["spec"].get("sources", [{}])[0].get("chart") == "burrito"
    ]
    repo_url = burrito_app["spec"]["sources"][0]["repoURL"]
    assert "://" not in repo_url  # Argo's OCI repoURL form is scheme-less
    registered = {
        o["stringData"]["url"]
        for o in _kind(objs, "Secret")
        if o["metadata"]["labels"].get("argocd.argoproj.io/secret-type") == "repository"
        and o["stringData"].get("enableOCI") == "true"
    }
    assert repo_url in registered


def test_each_layer_has_its_own_credential():
    # Sharing one credential across layers would hand every runner the
    # platform layer's grant on the automation App's private key.
    objs = _synth()
    refs = [
        ref["secretRef"]["name"]
        for layer in _kind(objs, "TerraformLayer")
        for ref in layer["spec"]["overrideRunnerSpec"]["envFrom"]
    ]
    assert len(refs) == len(set(refs))


def test_gcp_layers_authenticate_keylessly():
    # stage-1/prod-1 carry a google provider. Its credentials must be a
    # projected ServiceAccount token federated at STS — never a service
    # account key: terraform's GCP auth is keyless by rule.
    objs = _synth()
    configs = {
        cm["metadata"]["name"]: json.loads(cm["data"]["credential-config.json"])
        for cm in _kind(objs, "ConfigMap")
    }
    assert configs, "expected a GCP credential config for the google-provider layers"
    for config in configs.values():
        assert config["type"] == "external_account"
        assert config["credential_source"]["file"].startswith("/var/run/secrets/gcp")
        assert "burrito-plan@" in config["service_account_impersonation_url"]

    for layer in _kind(objs, "TerraformLayer"):
        spec = layer["spec"]["overrideRunnerSpec"]
        mounted = [
            v["configMap"]["name"] for v in spec.get("volumes", []) if "configMap" in v
        ]
        if not mounted:
            continue
        assert mounted[0] in configs
        (projected,) = [v for v in spec["volumes"] if "projected" in v]
        (source,) = projected["projected"]["sources"]
        assert source["serviceAccountToken"]["audience"] == "adanalife-burrito"
        assert spec["serviceAccountName"] == "burrito-runner"


def test_every_runner_container_is_bounded():
    # Plans run beside the live stream's OBS; an unbounded runner is a
    # co-tenant with no ceiling.
    layers = _kind(_synth(), "TerraformLayer")
    assert layers
    for layer in layers:
        spec = layer["spec"]["overrideRunnerSpec"]
        for resources in [spec["resources"]] + [
            c["resources"] for c in spec["initContainers"]
        ]:
            assert set(resources["requests"]) == {"cpu", "memory"}
            assert set(resources["limits"]) == {"cpu", "memory"}


def test_providers_come_from_a_cache_on_the_t5():
    # Every layer, not just the ones that happen to plan often: an uncached
    # `terraform init` downloads the providers onto the pod filesystem, which
    # sits on the disk etcd fsyncs to. The cache has to be on /var/mnt/data
    # (the T5 UserVolume) and reachable by the runner's uid.
    objs = _synth()
    layers = _kind(objs, "TerraformLayer")
    assert layers
    for layer in layers:
        spec = layer["spec"]["overrideRunnerSpec"]
        env = {e["name"]: e["value"] for e in spec["env"]}
        assert env["TF_PLUGIN_CACHE_DIR"] == PLUGIN_CACHE_DIR
        assert PLUGIN_CACHE_DIR.startswith("/var/mnt/data/")

        (host,) = [v for v in spec["volumes"] if "hostPath" in v]
        assert host["hostPath"]["path"] == PLUGIN_CACHE_DIR
        assert host["hostPath"]["type"] == "DirectoryOrCreate"
        assert host["name"] in [
            m["name"]
            for m in spec["volumeMounts"]
            if m["mountPath"] == PLUGIN_CACHE_DIR
        ]

        # A root-owned hostPath is unwritable by the runner without this.
        (chown,) = spec["initContainers"]
        assert chown["securityContext"]["runAsUser"] == 0
        assert chown["command"] == [
            "chown",
            f"{RUNNER_UID}:{RUNNER_UID}",
            PLUGIN_CACHE_DIR,
        ]


def test_the_plugin_cache_never_has_two_writers():
    # Terraform does not guarantee the plugin cache is concurrency safe, so
    # the shared directory is only sound while the controller schedules one
    # runner pod at a time.
    assert _values()["config"]["burrito"]["controller"]["maxConcurrentRunnerPods"] == 1


def test_the_plugin_cache_hostpath_is_admitted():
    # The runner pods mount the plugin cache as a hostPath, which the
    # cluster-wide PodSecurity baseline rejects; the tenant namespace must
    # carry the privileged exemption or no runner pod is ever created.
    (tenant,) = _values()["tenants"]
    labels = tenant["namespace"]["metadata"]["labels"]
    assert labels["pod-security.kubernetes.io/enforce"] == "privileged"


def test_server_is_never_unauthenticated():
    # The chart spells this out: with both basic auth and OIDC disabled the
    # server is publicly accessible. It is a UI that can reach terraform.
    server = _values()["config"]["burrito"]["server"]
    assert server["oidc"]["enabled"] or server["basicAuth"]["enabled"]


def test_oidc_client_secret_reaches_the_server_as_its_env_var():
    # Three names have to agree or the server silently loses its OIDC secret:
    # the ExternalSecret's target, the envFrom entry in the chart values, and
    # the key, which the chart consumes as an env var and so must BE the env
    # var name.
    objs = _synth()
    (secret,) = [
        es
        for es in _kind(objs, "ExternalSecret")
        if es["spec"]["target"]["name"] == "burrito-oidc-client-secret"
    ]
    assert [d["secretKey"] for d in secret["spec"]["data"]] == [
        "BURRITO_SERVER_OIDC_CLIENTSECRET"
    ]
    assert {"secretRef": {"name": secret["spec"]["target"]["name"]}} in _values()[
        "server"
    ]["deployment"]["envFrom"]


def test_apply_has_a_real_datastore_behind_it():
    # An apply replays the reviewed plan's artifact bundle
    # (applyWithoutPlanArtifact stays false), so a mocked in-memory datastore
    # makes the apply path inert — it reconciles forever and never schedules a
    # runner. Three things have to agree: mock off, a bucket named, and the
    # credential the datastore reads it with.
    storage = _values()["config"]["burrito"]["datastore"]["storage"]
    assert storage["mock"] is False
    assert storage["s3"]["bucket"]

    objs = _synth()
    (secret,) = [
        es
        for es in _kind(objs, "ExternalSecret")
        if es["spec"]["target"]["name"] == DATASTORE_SECRET
    ]
    # The keys are consumed as env vars, so they must BE the env var names.
    assert {d["secretKey"] for d in secret["spec"]["data"]} == {
        "AWS_ACCESS_KEY_ID",
        "AWS_SECRET_ACCESS_KEY",
        "AWS_REGION",
    }
    assert {"secretRef": {"name": DATASTORE_SECRET}} in _values()["datastore"][
        "deployment"
    ]["envFrom"]


def test_only_stage_and_prod_can_apply():
    # core holds IAM and Organizations; platform holds the automation App's
    # key; prod-1-data holds the resources that cannot be rebuilt from the
    # repo. Their apply path stays a workstation gesture. And because
    # overrideRunnerSpec is per-layer rather than per-action, marking one
    # appliable would also hand its hourly drift plan an admin credential —
    # so this is a wider decision than "can I click apply".
    assert {layer.name for layer in LAYERS if layer.appliable} == {
        "stage-1",
        "prod-1",
    }


def test_prod_data_layer_plans_with_prods_read_only_user():
    # prod-1-data is the prod account's state, so its runner holds that
    # account's read-only `burrito` key — the pair the shared `prod` prefix
    # resolves to without `appliable`. A prefix of its own would point ESO at
    # a parameter pair nothing seeds.
    by_name = {layer.name: layer for layer in LAYERS}
    assert by_name["prod-1-data"].sm_prefix == by_name["prod-1"].sm_prefix
    assert by_name["prod-1-data"].sm_key_prefix == "prod"


def test_credential_matches_whether_the_layer_can_apply():
    # The read-only user and the admin user are different SM parameters. A
    # layer wired to the wrong one either cannot plan or can silently write.
    objs = _synth()
    by_target = {
        es["spec"]["target"]["name"]: es for es in _kind(objs, "ExternalSecret")
    }
    for layer in LAYERS:
        secret = by_target[layer.secret_name]
        keys = [d["remoteRef"]["key"] for d in secret["spec"]["data"]]
        expected = "-apply-" if layer.appliable else "-"
        assert all(
            k.startswith(f"/k8s/burrito/{layer.sm_prefix}{expected}") for k in keys
        ), (
            layer.name,
            keys,
        )


def test_tailnet_ui_rides_the_shared_proxy_fleet():
    ing = next(
        i
        for i in _kind(_synth(), "Ingress")
        if i["spec"].get("ingressClassName") == "tailscale"
    )
    assert (
        ing["metadata"]["annotations"]["tailscale.com/proxy-group"] == "ingress-proxies"
    )


def test_console_reaches_layers_and_nothing_else():
    # The console's terraform panel reads layers and asks for plans; the grant
    # must not reach the runs (an apply is a TerraformRun), the repository, or
    # the runner credentials, and must not create or delete a layer.
    objs = _synth()
    role = next(r for r in _kind(objs, "Role") if r["metadata"]["name"] == ROLE)
    assert role["metadata"]["namespace"] == TENANT_NS
    for rule in role["rules"]:
        assert rule["resources"] == ["terraformlayers"]
        assert set(rule["verbs"]) <= {"get", "list", "watch", "patch"}
    binding = next(
        rb for rb in _kind(objs, "RoleBinding") if rb["metadata"]["name"] == ROLE
    )
    assert binding["roleRef"]["name"] == ROLE
    assert {(s["name"], s["namespace"]) for s in binding["subjects"]} == {
        ("tripbot-console", env) for env in CONSOLE_ENVS
    }


def test_controller_metrics_are_scraped_and_reach_the_cloud():
    # Burrito's own /metrics is the source of truth for the drift verdict (the
    # console exports only the last-run timestamp Burrito omits), and it takes
    # two files to land: the scrape annotations here, and an allowlist entry on
    # the cloud remote_write, since that destination keeps only named families.
    # Doing one without the other is the failure this pins — annotations alone
    # leave the alert blind, an allowlist entry alone matches nothing.
    annotations = _values()["controllers"]["deployment"]["podAnnotations"]
    assert annotations["prometheus.io/scrape"] == "true"
    assert annotations["prometheus.io/port"] == "8080"
    # podAnnotations replaces rather than merges, so the chart's own default has
    # to be restated in ours or it disappears.
    assert annotations["kubectl.kubernetes.io/default-container"] == "burrito"

    monitoring = MONITORING_VALUES.read_text()
    assert "burrito_terraform_layer_status" in monitoring


def test_console_patch_is_confined_to_the_plan_annotation():
    # `patch` could turn on autoApply; the admission policy is what keeps the
    # trial's safety property (nothing but Dana applies) with that verb granted.
    objs = _synth()
    (policy,) = _kind(objs, "ValidatingAdmissionPolicy")
    spec = policy["spec"]
    assert spec["failurePolicy"] == "Fail"
    (rule,) = spec["matchConstraints"]["resourceRules"]
    assert rule["resources"] == ["terraformlayers"]
    assert rule["operations"] == ["UPDATE"]
    (cond,) = spec["matchConditions"]
    for env in CONSOLE_ENVS:
        assert f"system:serviceaccount:{env}:tripbot-console" in cond["expression"]
    assert "object.spec == oldObject.spec" in {
        v["expression"] for v in spec["validations"]
    }
    (binding,) = _kind(objs, "ValidatingAdmissionPolicyBinding")
    assert binding["spec"] == {
        "policyName": policy["metadata"]["name"],
        "validationActions": ["Deny"],
    }
