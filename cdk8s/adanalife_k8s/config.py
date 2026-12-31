"""Per-environment configuration — the matrix knobs the Kustomize overlays vary.

One `EnvConfig` replaces the per-app `overlays/<env>` sprawl. Charts/constructs
read these fields instead of branching on env name inline. App-specific config
that *also* varies by env (the big vlc/tripbot literal blocks) is assembled in
each construct from these knobs; this table holds only the cross-app values.
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

# The fleet-wide supported-platform set, owned by platform-gateway (its Go
# adapter registry is the source of truth) and synced into this repo's
# platforms.json via `task platforms:sync`. Drives the per-platform mediamtx
# relay fan-out + every env's `platforms` (validated a subset below). The
# gateway/obs/playout Applications self-discover from their own repos' indexes,
# not from this file. Never hand-edit platforms.json — add an adapter in the
# gateway + re-sync.
_PLATFORMS_FILE = Path(__file__).resolve().parents[2] / "platforms.json"


def _load_supported_platforms() -> tuple[str, ...]:
    import json

    with _PLATFORMS_FILE.open() as f:
        return tuple(json.load(f)["platforms"])


SUPPORTED_PLATFORMS = _load_supported_platforms()


@dataclass(frozen=True)
class EnvConfig:
    name: str  # prod-1 | stage-1 | development | local
    namespace: str
    cluster: str  # minipc | k3d | local
    dns_base: str  # prod.whereisdana.today | stage... | dev...  ("" for local)
    secret_source: str = "eso"  # eso | local
    dashcam_mode: str = "hostpath"  # nfs | hostpath
    postgres_size: str = "5Gi"
    postgres_storage_class: str = ""  # "" = cluster default; local-path-retain on prod
    postgres_backup: bool = False
    # Run the database as the CNPG `pg` cluster (PITR via barman-cloud → S3)
    # instead of the postgres StatefulSet, which dev/local keep.
    cnpg: bool = False
    # Bootstrap the `pg` cluster by recovering from its own S3 archive, so a
    # lost volume is rebuilt from the committed spec. Off = the one-shot import
    # the cluster was first created with, whose source no longer exists.
    postgres_recovery_bootstrap: bool = False
    # Which archive the `pg` cluster writes: `pg-<env>-v<N>`. A rebuild bumps
    # it by one, and the new cluster recovers from N-1 while archiving to N —
    # barman refuses to archive into a prefix that already holds another
    # cluster's WAL.
    postgres_wal_generation: int = 1
    # "" → postgres co-locates in the app namespace (default, byte-identical
    # render). Set to an isolated namespace (e.g. "stage-1-data") to move the DB
    # StatefulSet + its ESO SecretStore out of the app namespace, so deleting the
    # app namespace can't drop the database. Apps reach it cross-namespace by the
    # Service FQDN. The dashcam PVC does NOT move (vlc mounts it; PVCs are
    # namespace-local) — it shifts to SupportingChart in the app namespace.
    data_namespace: str = ""
    external_dns_role_arn: str = (
        ""  # cert-manager DNS-01 Route53 role (per AWS account)
    )
    # Approximates the external-dns/traefik target for the platform-Helm render
    # only. Both components are task-installed from committed k8s/** values that
    # carry the node's DNS alias instead, so nothing reads this value into a
    # cluster — and it still holds the address of a network the mini-PC has left.
    lan_ip: str = "192.168.1.200"
    nfs_server: str = ""  # dashcam NFS export (nfs mode); from $NFS_SERVER at synth
    nfs_path: str = ""  # dashcam NFS path; from the $nfs_path_env var at synth
    # Which env var supplies this env's dashcam path. Both nfs envs now read the
    # shared $NFS_PATH, which points at the canonical regenerated _opt/clips
    # corpus (smaller, +faststart, fixes the corrupt airing clips). The override
    # mechanism stays generic — it let stage stream _opt while prod stayed on the
    # airing _all export during the regen — but no env diverges today. Falls back
    # to $NFS_PATH when an override is unset, so the golden render is unchanged.
    nfs_path_env: str = "NFS_PATH"
    nfs_pv_name: str = (
        "vlc-dashcam-nfs"  # PVs bind 1:1 — stage needs its own (vlc-dashcam-nfs-stage)
    )
    # --- background-music share -------------------------------------------------
    # A second, much smaller export on the same NAS holding the album beds OBS
    # plays as background audio (see the obs repo's OBS_BACKGROUND_AUDIO). It gets
    # its own PV rather than a subPath off the dashcam one because the dashcam PV
    # points at the clips corpus itself, not the share root — and mixing music
    # into the corpus directory would put it in the localize Job's path. Rendered
    # on the same envs as the dashcam PV (dashcam_mode == "nfs").
    music_nfs_path: str = ""  # from $MUSIC_NFS_PATH at synth
    music_pv_name: str = "obs-music-nfs"  # stage needs its own (PVs bind 1:1)
    # --- parked-clips share (stage only) ----------------------------------------
    # The pipeline's output export (`_opt`), whose `<corpus>/clips/` hold the
    # season-2 clips as they are rendered and ingested — stage's database, so
    # stage is where the console previews them. Stage playout mounts the claim
    # read-only beside its corpus so `/frame` and `/clip` can answer for a clip
    # that doesn't air here yet; nothing in it reaches the playlist. Empty means
    # no PV/PVC — prod never mounts the NAS in its stream path
    # (decisions/prod-stream-path-no-nas-dependency).
    parked_pv_name: str = ""
    parked_nfs_path: str = ""  # from $PARKED_NFS_PATH at synth
    # --- node-local dashcam corpus (the NFS<->local serving toggle) -------------
    # When True, a node-local `vlc-dashcam-local` PVC (local-path, on the minipc)
    # is emitted beside the NFS PVC, and the one-shot copy Job (DashcamLocalizeChart)
    # is rendered. It's the durable corpus *cache* — vlc can serve the stream off
    # the T5 USB SSD instead of the NAS. The cache persists across the mount flip, so
    # toggling vlc back to NFS never discards it; the NFS PVC always stays defined
    # as the instant fallback while the local copy is (re)populated. Which source
    # vlc actually mounts is the tripbot repo's `dashcam_source` flag — this flag
    # only governs whether the local PVC + copy Job exist. Off by default (golden
    # render unchanged). To adopt local serving on an env: flip this on, apply, run
    # `task k8s:<env>:dashcam-localize`, then point vlc at it (dashcam_source=local).
    dashcam_local_enabled: bool = False
    # Size of the node-local corpus PVC. The regenerated _opt/clips corpus is
    # ~630 GB; this leaves headroom without crowding the other local-path PVCs.
    dashcam_local_size: str = "700Gi"
    # Serve the relay's stream over LL-HLS as well as RTSP (adds the muxer's
    # :8888 listener to the container and the Service). Off by default; it's how
    # a native client reads the raw pre-OBS dashcam feed without an iGPU slot.
    mediamtx_hls: bool = False
    # Platforms this env runs a per-platform mediamtx relay for. Set from
    # SUPPORTED_PLATFORMS on the minipc envs; twitch-only on the test envs.
    platforms: tuple[str, ...] = ("twitch",)

    @property
    def data_ns(self) -> str:
        """Namespace the stateful data unit (postgres + its SecretStore) lands in:
        the app namespace by default, or the isolated one when data_namespace set."""
        return self.data_namespace or self.namespace

    @property
    def data_isolated(self) -> bool:
        """True when postgres lives in its own namespace, split from the app ns."""
        return bool(self.data_namespace) and self.data_namespace != self.namespace


# Stage and dev share the adanalife-stage account → same ExternalDNSRole ARN.
_STAGE_ROLE = "arn:aws:iam::413585268653:role/ExternalDNSRole"
_PROD_ROLE = "arn:aws:iam::704461573429:role/ExternalDNSRole"


# Per-env table — the source of truth for env-varying config.
ENVS: dict[str, EnvConfig] = {
    "prod-1": EnvConfig(
        name="prod-1",
        namespace="prod-1",
        cluster="minipc",
        dashcam_local_enabled=True,  # serve the corpus off the minipc's T5 USB SSD
        dns_base="prod.whereisdana.today",
        dashcam_mode="nfs",
        postgres_size="50Gi",
        postgres_storage_class="local-path-retain",
        postgres_backup=True,
        external_dns_role_arn=_PROD_ROLE,
        # Streams the shared $NFS_PATH — now the canonical regenerated _opt/clips
        # corpus, cut over from the airing _all export once the regen completed.
        nfs_pv_name="vlc-dashcam-nfs",
        # The DB lives in its own namespace so a `kubectl delete ns prod-1` can't
        # take years of irreplaceable data.
        data_namespace="prod-1-data",
        # The database is the CloudNativePG cluster `pg` (`pg-rw`).
        cnpg=True,
        # The full supported set gets a per-platform mediamtx relay here; a new
        # platform gets one automatically on the next sync. The gateway/obs/
        # playout workloads self-discover from their own repos' indexes and park
        # at replicas:0 until a console scale-up, so this list only governs the
        # infra-authored relay fan-out.
        platforms=SUPPORTED_PLATFORMS,
        # The native app's raw-feed player reads the relay's LL-HLS muxer; it
        # only repackages the passthrough H.264, so it costs no iGPU encode slot.
        mediamtx_hls=True,
    ),
    "stage-1": EnvConfig(
        name="stage-1",
        namespace="stage-1",
        cluster="minipc",
        dns_base="stage.whereisdana.today",
        dashcam_mode="nfs",
        postgres_size="10Gi",
        postgres_storage_class="local-path",
        cnpg=True,
        postgres_recovery_bootstrap=True,
        external_dns_role_arn=_STAGE_ROLE,
        nfs_pv_name="vlc-dashcam-nfs-stage",
        music_pv_name="obs-music-nfs-stage",
        parked_pv_name="dashcam-parked-nfs-stage",
        # Stage reads the shared $NFS_PATH (= the canonical _opt/clips corpus),
        # same as prod, but keeps its own PV name (PVs bind 1:1).
        # postgres + its SecretStore land in stage-1-data, so a
        # `kubectl delete ns stage-1` can't take the DB. Same isolation as prod-1;
        # development and local co-locate the DB in the app namespace.
        data_namespace="stage-1-data",
        # Full supported set → one mediamtx relay per platform on stage too
        # (the gateway/obs/playout Applications self-discover from their repos).
        platforms=SUPPORTED_PLATFORMS,
        # Same LL-HLS muxer as prod, so the native app has a stage feed to point at.
        mediamtx_hls=True,
    ),
    "development": EnvConfig(
        name="development",
        namespace="development",
        cluster="k3d",
        dns_base="dev.whereisdana.today",
        dashcam_mode="hostpath",
        external_dns_role_arn=_STAGE_ROLE,
        platforms=("twitch",),
    ),
    "local": EnvConfig(
        name="local",
        namespace="default",
        cluster="local",
        dns_base="",
        secret_source="local",
        dashcam_mode="hostpath",
        platforms=("twitch",),
    ),
}


# Guard: an env can only list platforms the gateway has an adapter for.
for _name, _env in ENVS.items():
    _unknown = tuple(p for p in _env.platforms if p not in SUPPORTED_PLATFORMS)
    if _unknown:
        raise ValueError(
            f"{_name}: platforms {_unknown} not in SUPPORTED_PLATFORMS "
            f"{SUPPORTED_PLATFORMS} — add an adapter in platform-gateway + run `task platforms:sync`"
        )

# The envs on the minipc cluster (prod-1, stage-1), in ENVS order — the set the
# minipc Argo install manages.
MINIPC_ENVS = tuple(name for name, env in ENVS.items() if env.cluster == "minipc")


def load_env(name: str) -> EnvConfig:
    try:
        env = ENVS[name]
    except KeyError:
        raise SystemExit(f"unknown env {name!r}; known: {', '.join(ENVS)}")
    from dataclasses import replace

    # NFS coordinates are deployment-host-specific (gitignored in Kustomize as
    # dashcam-nfs.local.yaml); thread them in from the environment at synth so
    # they never get committed. Placeholders match the legacy .example render.
    if env.dashcam_mode == "nfs":
        # Each env reads its own path var, falling back to the shared $NFS_PATH
        # (now the canonical regenerated _opt/clips corpus) — so an unset override
        # renders identically to before (and the committed golden keeps the
        # placeholder). No env overrides today; the mechanism stays for the next
        # time one env needs to run ahead of another on a fresh corpus.
        nfs_path = os.environ.get(env.nfs_path_env) or os.environ.get(
            "NFS_PATH", "<export path>"
        )
        env = replace(
            env,
            nfs_server=os.environ.get("NFS_SERVER", "<NFS server address>"),
            nfs_path=nfs_path,
            music_nfs_path=os.environ.get("MUSIC_NFS_PATH", "<music export path>"),
            parked_nfs_path=os.environ.get("PARKED_NFS_PATH", "<parked export path>"),
        )
    return env
