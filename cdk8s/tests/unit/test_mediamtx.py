"""MediaMTX relay tests — the declared replica count per env, and the
publisher-takeover posture of the dashcam path.

Replica counts on platform workloads are runtime-owned (the mediamtx appset
ignores .spec.replicas), so what git declares is only the birth state. Every env
births parked and a console scale-up activates the relay. A flip either way is
silent — the synthed dist just changes — so it's asserted here.
"""

import pytest
from cdk8s import Testing as K8sTesting

from adanalife_k8s.charts import MediamtxChart
from adanalife_k8s.config import load_env
from adanalife_k8s.naming import CONFIG_HASH_ANNOTATION, config_hash


def _synth(env_name, platform="twitch"):
    app = K8sTesting.app()
    chart = MediamtxChart(app, "t", env=load_env(env_name), platform=platform)
    return K8sTesting.synth(chart)


def _replicas(env_name):
    deploys = [o for o in _synth(env_name) if o["kind"] == "Deployment"]
    assert len(deploys) == 1
    return deploys[0]["spec"]["replicas"]


@pytest.mark.parametrize("env_name", ["stage-1", "prod-1"])
def test_relays_are_declared_parked(env_name):
    assert _replicas(env_name) == 0


@pytest.mark.parametrize("env_name", ["stage-1", "prod-1"])
def test_dashcam_path_rejects_a_second_publisher(env_name):
    # playout's rolling deploys assume a held path can't be stolen: the
    # incoming pod waits for it to free. MediaMTX's default (kick the current
    # publisher) would reintroduce the takeover this guards against, so the
    # override must stay declared on the path.
    cms = [o for o in _synth(env_name) if o["kind"] == "ConfigMap"]
    assert len(cms) == 1
    config = cms[0]["data"]["mediamtx.yml"]
    assert "overridePublisher: no" in config.split("dashcam:", 1)[1]


@pytest.mark.parametrize("env_name", ["stage-1", "prod-1"])
def test_pod_template_carries_the_config_digest(env_name):
    # mediamtx.yml is a subPath mount, so a ConfigMap-only edit reaches a
    # running pod only if the template changes and the Deployment rolls.
    objs = _synth(env_name)
    cm = next(o for o in objs if o["kind"] == "ConfigMap")
    deploy = next(o for o in objs if o["kind"] == "Deployment")
    annotations = deploy["spec"]["template"]["metadata"]["annotations"]
    assert annotations[CONFIG_HASH_ANNOTATION] == config_hash(cm["data"])


def test_hls_is_minipc_only():
    # The muxer repackages the passthrough H.264 for a native client; the minipc
    # envs serve it, the test envs stay RTSP-only, so the env gate has to hold.
    def _config(objs):
        return next(o for o in objs if o["kind"] == "ConfigMap")["data"]["mediamtx.yml"]

    def _svc_ports(objs):
        svc = next(o for o in objs if o["kind"] == "Service")
        return {p["name"] for p in svc["spec"]["ports"]}

    for env_name in ("stage-1", "prod-1"):
        objs = _synth(env_name)
        assert "hls: yes" in _config(objs) and "hlsAddress: :8888" in _config(objs)
        assert "hls" in _svc_ports(objs)

    for env_name in ("development", "local"):
        objs = _synth(env_name)
        assert "hls: no" in _config(objs)
        assert "hls" not in _svc_ports(objs)


@pytest.mark.parametrize("env_name", ["stage-1", "prod-1"])
def test_go_collects_before_the_memory_limit(env_name):
    # Without room between the two, an /hls viewer on a high-bitrate clip gets
    # the relay OOMKilled, and the public stream with it.
    deploy = next(o for o in _synth(env_name) if o["kind"] == "Deployment")
    (relay,) = deploy["spec"]["template"]["spec"]["containers"]
    (soft,) = [e["value"] for e in relay["env"] if e["name"] == "GOMEMLIMIT"]
    hard = relay["resources"]["limits"]["memory"]
    assert int(soft.removesuffix("MiB")) <= 0.8 * int(hard.removesuffix("Mi"))


def test_unused_protocols_are_off():
    # MediaMTX turns each of these on unless told otherwise.
    (cm,) = [o for o in _synth("prod-1") if o["kind"] == "ConfigMap"]
    config = cm["data"]["mediamtx.yml"].splitlines()
    for protocol in ("rtmp", "webrtc", "srt", "moq"):
        assert f"{protocol}: no" in config
