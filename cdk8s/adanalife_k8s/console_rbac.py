"""The read grants infra hands each env's tripbot-console in namespaces the
console's own AppProject cannot reach (argocd, burrito, arc-runners): one Role
+ RoleBinding shape, and the one list of envs that run a console.
"""

from __future__ import annotations

import imports.k8s as k8s
from constructs import Construct

# One console per env, both on the minipc cluster. Namespace == env name, as
# everywhere else. A console env missing here 403s that console's Argo,
# terraform and runner panels.
CONSOLE_ENVS = ("prod-1", "stage-1")


def console_rbac(
    scope: Construct,
    *,
    name: str,
    namespace: str,
    rule: k8s.PolicyRule,
    envs: tuple[str, ...] = CONSOLE_ENVS,
    id: str = "console",
) -> None:
    """A Role holding `rule` in `namespace`, bound to the `tripbot-console`
    ServiceAccount of every env in `envs`."""
    metadata = k8s.ObjectMeta(name=name, namespace=namespace)
    k8s.KubeRole(scope, f"{id}-role", metadata=metadata, rules=[rule])
    k8s.KubeRoleBinding(
        scope,
        f"{id}-rolebinding",
        metadata=metadata,
        role_ref=k8s.RoleRef(
            api_group="rbac.authorization.k8s.io", kind="Role", name=name
        ),
        subjects=[
            k8s.Subject(kind="ServiceAccount", name="tripbot-console", namespace=env)
            for env in envs
        ],
    )
