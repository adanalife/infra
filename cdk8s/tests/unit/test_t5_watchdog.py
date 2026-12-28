"""T5 watchdog tests.

The load-bearing assertion is that the watchdog can survive the fault it exists
to catch: it holds no hostPath, so kubelet can't strand it in
CreateContainerError the way it stranded every T5-mounting pod on 2026-09-13.
The rest pins the two reboot-loop guards (run the probe's own self-check) and the
Argo posture — minipc-only, MANUAL sync, since an armed trigger reboots the node
that runs prod.
"""

import subprocess
import sys
from pathlib import Path

from cdk8s import Chart
from cdk8s import Testing as K8sTesting

from adanalife_k8s.charts import ArgoCDChart
from adanalife_k8s.constructs.node_event import NODE_EVENT_FILE
from adanalife_k8s.constructs.t5_watchdog import (
    NAME,
    NAMESPACE,
    TALOSCONFIG_SSM_KEY,
    T5Watchdog,
)
from adanalife_k8s.naming import CONFIG_HASH_ANNOTATION, config_hash

_DEV = dict(cluster="k3d")


def _synth():
    app = K8sTesting.app()
    chart = Chart(app, "t")
    T5Watchdog(chart)
    return K8sTesting.synth(chart)


def _by(objs, kind):
    return [o for o in objs if o["kind"] == kind]


def _deploy(objs):
    return next(o for o in _by(objs, "Deployment") if o["metadata"]["name"] == NAME)


def _pod(objs):
    return _deploy(objs)["spec"]["template"]["spec"]


def _script(objs):
    cm = next(o for o in _by(objs, "ConfigMap") if o["metadata"]["name"] == NAME)
    return cm["data"]["t5probe.py"]


def test_probe_selfcheck_passes():
    # The probe's own trigger-boundary asserts: below CONFIRM, inside the startup
    # grace, and after latching must all refuse to reboot. Runs the exact script
    # text that ships in the ConfigMap.
    r = subprocess.run(
        [sys.executable, "-c", _script(_synth()), "--selftest"],
        capture_output=True,
        text=True,
    )
    assert r.returncode == 0, r.stderr
    assert "selftest ok" in r.stdout


def test_disk_trigger_ships_log_only_with_the_line_grafana_pages_on():
    # A reboot cannot fix a failing internal drive, so the disk trigger only
    # logs; the Grafana rule matches this text, so the two must agree.
    objs = _synth()
    env = {e["name"]: e.get("value") for e in _pod(objs)["containers"][0]["env"]}
    assert env["DRY_RUN"] == "true"
    alerts = Path(__file__).parents[3] / "terraform/platform/grafana-alerts.tf"
    assert f"TRIGGER ({env['PROBE_PATH']}" in alerts.read_text()
    assert 'log(f"!! TRIGGER ({reason})' in _script(objs)
    assert 'reboot(f"{PATH} unreadable' in _script(objs)


def test_network_trigger_ships_log_only_and_dials_addresses():
    # Arming the network reboot is a deliberate flip of its own gate, and the
    # targets are addresses: a name would put DNS, which fails with the network,
    # into the probe.
    env = {e["name"]: e.get("value") for e in _pod(_synth())["containers"][0]["env"]}
    assert env["NET_DRY_RUN"] == "true"
    for target in env["NET_TARGETS"].split(","):
        host, port = target.rsplit(":", 1)
        assert all(part.isdigit() for part in host.split(".")) and port.isdigit()


def test_holds_no_host_mount():
    # The whole point of probing over the Talos API: a pod with a hostPath into
    # /var/mnt would be stranded by the same fault it watches for.
    pod = _pod(_synth())
    assert not [v for v in pod["volumes"] if "hostPath" in v]
    assert not pod.get("hostNetwork") and not pod.get("hostPid")


def test_runs_unprivileged_on_a_read_only_rootfs():
    for c in _pod(_synth())["containers"] + _pod(_synth())["initContainers"]:
        sc = c["securityContext"]
        assert sc["runAsNonRoot"] and sc["readOnlyRootFilesystem"]
        assert not sc["allowPrivilegeEscalation"]
        assert sc["capabilities"]["drop"] == ["ALL"]


def test_talosconfig_is_optional_and_comes_from_the_shared_parameter():
    objs = _synth()
    vol = next(v for v in _pod(objs)["volumes"] if v["name"] == "talosconfig")
    # Optional so a cluster without the seeded parameter still schedules.
    assert vol["secret"]["optional"] is True
    es = next(o for o in _by(objs, "ExternalSecret"))
    assert es["spec"]["data"][0]["remoteRef"]["key"] == TALOSCONFIG_SSM_KEY


def test_argo_application_is_minipc_only_and_manual_sync():
    objs = K8sTesting.synth(ArgoCDChart(K8sTesting.app(), "argo"))
    appset = next(
        o for o in _by(objs, "ApplicationSet") if o["metadata"]["name"] == NAME
    )
    spec = appset["spec"]["template"]["spec"]
    assert spec["destination"]["namespace"] == NAMESPACE
    # MANUAL sync: no `automated` block — rebooting prod's node lands by hand.
    assert "automated" not in spec["syncPolicy"]
    infra = next(o for o in _by(objs, "AppProject") if o["metadata"]["name"] == "infra")
    assert NAMESPACE in {d["namespace"] for d in infra["spec"]["destinations"]}
    # CreateNamespace=true makes the Namespace a PreSync resource.
    assert "Namespace" in {c["kind"] for c in infra["spec"]["clusterResourceWhitelist"]}


def test_dev_omits_the_watchdog():
    objs = K8sTesting.synth(ArgoCDChart(K8sTesting.app(), "argo", **_DEV))
    assert not [o for o in _by(objs, "ApplicationSet") if o["metadata"]["name"] == NAME]
    infra = next(o for o in _by(objs, "AppProject") if o["metadata"]["name"] == "infra")
    assert NAMESPACE not in {d["namespace"] for d in infra["spec"]["destinations"]}


def test_pod_template_carries_the_config_digest():
    # Python reads the scripts once at startup, so a probe edit only lands if the
    # Deployment rolls.
    objs = _synth()
    cm = next(o for o in _by(objs, "ConfigMap") if o["metadata"]["name"] == NAME)
    annotations = _deploy(objs)["spec"]["template"]["metadata"]["annotations"]
    assert annotations[CONFIG_HASH_ANNOTATION] == config_hash(cm["data"])


def test_pod_can_write_events_and_nothing_else():
    # The Event before a reboot is the record that survives it; the Role behind
    # it grants exactly `create` on `events` in the watchdog's own namespace.
    objs = _synth()
    assert _pod(objs)["serviceAccountName"] == NAME
    role = next(o for o in _by(objs, "Role"))
    assert role["metadata"]["namespace"] == NAMESPACE
    assert role["rules"] == [
        {"apiGroups": [""], "resources": ["events"], "verbs": ["create"]}
    ]
    binding = next(o for o in _by(objs, "RoleBinding"))
    assert binding["subjects"] == [
        {"kind": "ServiceAccount", "name": NAME, "namespace": NAMESPACE}
    ]


def test_event_emit_never_raises_without_a_cluster():
    # A failed Event must never stand between the watchdog and its action.
    cm = next(o for o in _by(_synth(), "ConfigMap") if o["metadata"]["name"] == NAME)
    r = subprocess.run(
        [
            sys.executable,
            "-c",
            cm["data"][NODE_EVENT_FILE]
            + "\nassert emit('t5-watchdog', 'NodeReboot', 'x', timeout=1) is False\n",
        ],
        capture_output=True,
        text=True,
    )
    assert r.returncode == 0, r.stderr
    assert "event not written" in r.stdout
