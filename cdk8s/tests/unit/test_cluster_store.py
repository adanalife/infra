"""The cluster store's namespace allowlist covers every ExternalSecret using it.

The allowlist lives in a hand-applied kustomize file, not cdk8s, so a new
platform ExternalSecret can synth and deploy fine and still never sync.
"""

import pathlib

import yaml

ROOT = pathlib.Path(__file__).parents[3]


def test_every_cluster_store_consumer_is_allowlisted():
    store = yaml.safe_load(
        (
            ROOT / "k8s/external-secrets/cluster-store/cluster-parameter-store.yml"
        ).read_text()
    )
    allowed = {ns for c in store["spec"]["conditions"] for ns in c["namespaces"]}
    used = {
        o["metadata"]["namespace"]
        for doc in (ROOT / "cdk8s/dist").glob("*.k8s.yaml")
        for o in yaml.safe_load_all(doc.read_text())
        if o
        and o["kind"] == "ExternalSecret"
        and o["spec"].get("secretStoreRef", {}).get("kind") == "ClusterSecretStore"
    }
    assert used, "no cluster-store consumers found; is dist/ synthesized?"
    assert used <= allowed, used - allowed
