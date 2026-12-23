# Grafana Cloud dashboards-as-code via the grafana/grafana provider.
#
# The Grafana Cloud stack is single-tenant — one stack serves stage-1, prod-1
# and development — which is why the whole Grafana surface lives in this
# env-agnostic workspace rather than an env root. The provider auths against
# the stack URL using a service account API token, both pulled from the
# `/platform/grafana-cloud-api` SSM parameter (declared in secrets.tf).
#
# Dashboard JSON lives in ./grafana-dashboards/. Each `grafana_dashboard`
# resource references a JSON file via `file()`; the JSON is the same
# format Grafana exports from the UI's "Share → Export" flow, with
# datasource UIDs replaced by the DS_ template variables that the
# provider substitutes at apply time. Round-trip flow:
#   1. Build/edit a dashboard in the UI.
#   2. Share → Export → "Export for sharing externally" off, copy JSON.
#   3. Save into grafana-dashboards/<name>.json (or update in place).
#   4. `task tf:platform:apply` to apply.

locals {
  grafana_creds = jsondecode(data.aws_ssm_parameter.grafana_cloud_api.value)
}

provider "grafana" {
  url  = lookup(local.grafana_creds, "GRAFANA_CLOUD_URL", "https://placeholder.grafana.net")
  auth = lookup(local.grafana_creds, "GRAFANA_CLOUD_API_TOKEN", "placeholder")
  # Synthetic Monitoring is a separate API behind a separate token; the
  # dashboard credentials above cannot reach it. Set here rather than on an
  # aliased provider because every Grafana resource in this workspace shares
  # one stack. See grafana-synthetic-monitoring.tf for the checks.
  sm_access_token = data.aws_ssm_parameter.grafana_sm_access.value
  # SM access tokens are region-scoped, and the provider's default sm_url is
  # the region-less endpoint, which rejects a regional token as
  # "invalid API token" — a 403 that reads like a bad credential. The region
  # is the tail of the stack's Prometheus host
  # (prometheus-prod-66-prod-us-east-3 → us-east-3).
  sm_url = "https://synthetic-monitoring-api-us-east-3.grafana.net"
}

# Datasource UIDs follow the pattern grafanacloud-<slug>-{prom,logs,traces}
# in Grafana Cloud. Looking up by name returns the live UID, which the
# dashboard JSON interpolates via the DS_PROMETHEUS / DS_LOKI / DS_TEMPO
# template variables.
data "grafana_data_source" "prometheus" {
  name = "grafanacloud-${lookup(local.grafana_creds, "GRAFANA_CLOUD_STACK_SLUG", "placeholder")}-prom"
}

data "grafana_data_source" "loki" {
  name = "grafanacloud-${lookup(local.grafana_creds, "GRAFANA_CLOUD_STACK_SLUG", "placeholder")}-logs"
}

data "grafana_data_source" "tempo" {
  name = "grafanacloud-${lookup(local.grafana_creds, "GRAFANA_CLOUD_STACK_SLUG", "placeholder")}-traces"
}

# Stack-billing datasource. Exposes the grafanacloud_* metrics (active series,
# log volume, billable users, etc.) that Grafana Cloud emits about the stack
# itself — used for the metrics-budget alert.
data "grafana_data_source" "usage" {
  name = "grafanacloud-usage"
}

resource "grafana_folder" "tripbot" {
  title = "TripBot"
}

# Dashboards about the cluster and the node rather than the stream: what a
# pod, the minipc or the iGPU is doing, whichever service runs on it. The
# alert rules stay in the TripBot folder — the notification policy groups on
# grafana_folder.
resource "grafana_folder" "platform" {
  title = "Platform"
}

# Experimental dashboards that demo visualization techniques — heatmaps,
# state timelines, Paretos, direct labeling, small multiples — on real
# tripbot/vlc data. Once a technique earns its keep the panel is
# promoted into one of the canonical dashboards in the TripBot folder
# and the experiment retired.
resource "grafana_folder" "lab" {
  title = "Lab"
}

# Each dashboard JSON file uses sentinel datasource UIDs that the
# `dashboard()` helper below swaps for the real per-stack UIDs at apply
# time. Sentinels (not Grafana's own ${DS_FOO} __inputs syntax) so
# Grafana's own ${variable:format} query interpolation in panel exprs
# keeps working untouched.
#
#   __DS_PROMETHEUS__  →  the VictoriaMetrics DS uid (see below)
#   __DS_LOKI__        →  loki DS uid
#   __DS_TEMPO__       →  tempo DS uid
locals {
  # Filenames carry no sort-order number — ordering lives in each dashboard's
  # title ("NN — Name"), which is what Grafana sorts on. This keeps a reorder
  # to a one-line title edit instead of a file rename + state move. Listed
  # here in display order for readability only (a set is unordered).
  dashboard_files = toset([
    "launch-stream-at-a-glance",
    "stream-health-playout-to-mediamtx", # playout OTLP push + MediaMTX relay scrape — the dashcam publish path into the relay (playout 0.6.0 metrics)
    "stream-health-obs-to-platforms",    # the egress half: obs_* per-platform frame/bitrate/congestion health, emitted by tripbot
    "service-health-tripbot",
    "service-health-onscreens-server",
    "service-health-platform-gateway", # gateway façade request metrics + the Twitch Helix rate-limit/error panels that replace tripbot's in-process ones at cutover (platform-gateway#14)
    "service-health-tripbot-console",  # the admin live console: SSE clients, its own HTTP surface, and its view of per-platform component health
    "igpu-performance",                # hand-built for the Iris Xe (engine-util + frequency); the integrated GPU only emits 4 of xpumanager's metrics, so the vendored discrete-GPU dashboard couldn't populate
    "twitch-chat-activity",            # titled "Chat Activity" and scoped by its platform selector; the filename and uid keep the older name so links and state hold
    "logs-and-errors",
    "postgres-pool",
    "http-routes",
    "application-latency-commands-and-db",
    "platform-services",
    "miles-leaderboard",         # all-time per-viewer miles, read from tripbot's /api/stats/community over the tripbot-api datasource rather than from a metric (grafana-tripbot-api.tf)
    "radio",                     # the fleet's own Icecast/Liquidsoap stations: on air, listeners, library, per-track loudness gain, and the stream's fallback beside them
    "video-pipeline-quiet-gate", # time the pipeline held for a quiet audience vs ran heavy steps, beside prod's OBS frame skips (video-pipeline's workflow-controller metrics)
    # The vlc-server graveyard (titled 90/92 so they sort below everything).
    # vlc-server was deleted 2026-07-17 (tripbot#1135) and emits nothing;
    # these two chart only vlc-server-labeled series and are permanently dark.
    "service-health-vlc-server",
    "tripbot-to-vlc-traffic",
    # Community dashboards from grafana.com, vendored as JSON so the
    # version is pinned and diffable. Pre-processing applied at vendor
    # time: __inputs/__requires stripped, ${datasource} / ${DS_PROMETHEUS}
    # swapped for the project's __DS_PROMETHEUS__ sentinel, .id removed,
    # .uid set to a stable slug.
    "kubernetes-views-global", # grafana.com/dashboards/15757 — modern cluster view
    "kubernetes-views-pods",   # grafana.com/dashboards/15760 — modern pods view
    "node-exporter-full",      # grafana.com/dashboards/1860
  ])
  # The subset of dashboard_files filed under the Platform folder; the rest
  # stay in TripBot. Moving a dashboard between the two is a one-line edit
  # here — its uid, and so every link to it, is unchanged.
  platform_dashboard_files = toset([
    "igpu-performance",
    "platform-services",
    "kubernetes-views-global",
    "kubernetes-views-pods",
    "node-exporter-full",
  ])
  dashboard_substitutions = {
    # Dashboards read the in-cluster VictoriaMetrics over PDC
    # (grafana-victoria-metrics.tf), not the cloud Mimir tenant: VM holds
    # every scraped and every OTLP-pushed series at full fidelity, stage-1
    # included, with no active-series cap, so a panel there costs the cloud
    # nothing and never goes blank because a family fell off the keep-list.
    # The alert rules keep evaluating against grafanacloud-prom (see
    # grafana-alerts.tf) — a rule pointed at a store that lives on the
    # minipc reads NoData exactly when the minipc is the problem. Flip this
    # one line back to data.grafana_data_source.prometheus.uid to return
    # every dashboard to Mimir.
    "__DS_PROMETHEUS__" = grafana_data_source.victoria_metrics.uid
    "__DS_LOKI__"       = data.grafana_data_source.loki.uid
    "__DS_TEMPO__"      = data.grafana_data_source.tempo.uid
  }
}

resource "grafana_dashboard" "tripbot" {
  for_each = local.dashboard_files
  folder   = contains(local.platform_dashboard_files, each.key) ? grafana_folder.platform.uid : grafana_folder.tripbot.uid
  # Wrapped in sensitive() so plan/apply renders "(sensitive value)" instead
  # of the full JSON diff — the dashboards are dashboards-as-code from the
  # files in ./grafana-dashboards/, and the noisy multi-thousand-line diffs
  # drown out everything else in the plan.
  config_json = sensitive(replace(
    replace(
      replace(
        file("${path.module}/grafana-dashboards/${each.key}.json"),
        "__DS_PROMETHEUS__", local.dashboard_substitutions["__DS_PROMETHEUS__"]
      ),
      "__DS_LOKI__", local.dashboard_substitutions["__DS_LOKI__"]
    ),
    "__DS_TEMPO__", local.dashboard_substitutions["__DS_TEMPO__"]
  ))
}

locals {
  lab_dashboard_files = toset([
    "visualization-lab",
  ])
}

resource "grafana_dashboard" "lab" {
  for_each = local.lab_dashboard_files
  folder   = grafana_folder.lab.uid
  config_json = sensitive(replace(
    replace(
      replace(
        file("${path.module}/grafana-dashboards/${each.key}.json"),
        "__DS_PROMETHEUS__", local.dashboard_substitutions["__DS_PROMETHEUS__"]
      ),
      "__DS_LOKI__", local.dashboard_substitutions["__DS_LOKI__"]
    ),
    "__DS_TEMPO__", local.dashboard_substitutions["__DS_TEMPO__"]
  ))
}
