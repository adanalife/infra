// Grafana Cloud alert rules for the tripbot → OBS broadcast chain.
//
// Provisioned via terraform: the rules show up in Grafana's Alerting → Alert
// rules UI under the "TripBot" folder + "stream-health" rule group. The root
// notification policy (defined below) routes every rule to the discord-alerts
// contact point — same Discord channel tripbot's reportCmd posts to.
//
// Each rule follows the standard three-step shape:
//   A) prometheus query (instant), returns the metric
//   C) threshold expression on A, fires when the predicate is true
// No B reducer is needed because the queries are already instant.

locals {
  alert_eval_interval_seconds = 60

  // Streaming platforms, read from the repo's platforms.json rather than
  // restated here. That file is the fleet-wide supported set — generated from
  // the gateway's provider.SupportedPlatforms and synced in via
  // `task platforms:sync` — and it already drives the per-platform mediamtx
  // relay fan-out, so a platform added there gains lost-visibility coverage on
  // the next apply with no edit to this file.
  //
  // Drives the dynamic per-platform "stream metrics absent" canary below, the
  // rule that reports when tripbot stops emitting obs_* at all and every other
  // stream-health rule for that platform silently goes blind. The other
  // stream-health rules self-scale via `by (service_platform)` and don't need
  // the list.
  //
  // Deliberately the desired set, not an observed one: a platform is listed even
  // while parked, because the canary is gated on the console reporting that
  // platform's OBS as meant to be up. Discovering platforms from live metrics
  // instead would be self-defeating — a platform whose telemetry has vanished is
  // exactly what this canary exists to catch, and it would drop out of its own
  // coverage at the moment it broke.
  stream_platforms = jsondecode(file("${path.module}/../../platforms.json"))["platforms"]

  // Mode gate. AND a stream-health rule's query with this to silence it while
  // the component it watches is intentionally parked — the console scales a
  // platform's obs/mediamtx to 0 in dark/chat-only/off — and arm it only when
  // that component is meant to be running (live). console_platform_component_up
  // is the console's live read of desired replicas, emitted on the app-metrics
  // path; KSM exports the same counts but Grafana Cloud lags/trims them by ~an
  // hour, so the alerts can't join against KSM. The metric is prod-only, so the
  // service_platform join also keeps stage series out (stage never pages).
  //
  // Every rule using it carries a service_platform label on its result and joins
  // on it, so one platform's gate never arms or disarms another's. The
  // gate-metric deadman (gate-health group) pages if
  // console_platform_component_up disappears, so a lost gate signal is loud
  // rather than a silent un-arming.
  obs_mode_gate = "and on (service_platform) (console_platform_component_up{component=\"obs\", deployment_environment=\"prod-1\"} > 0)"

  // Stamps a `cause` label on a frame-skip rule's result: "pipeline" when a
  // heavy video-pipeline step was working beside the stream over the window
  // the rule reads, "unexplained" otherwise. The pipeline's batches share the
  // single node with prod OBS and are the one co-tenant known to make it skip,
  // so the label separates "a batch is working, stop it or wait it out" from
  // "nothing heavy is running and it is skipping anyway".
  //
  // argo_workflows_video_pipeline_heavy_step_seconds is a gauge the
  // workflow controller exports for the pipeline's heavy steps (auto-trim,
  // render, embed): the seconds one has been running, per `step`. It keeps its
  // last value after the step ends, so the test is whether it moved, not
  // whether it exists. Scraped once a minute, it changes once for each minute
  // a step runs: more than 4 changes in 10m is a step that ran for most of the
  // last ten minutes. A pipeline pod that is only waiting for a quiet audience,
  // or a batch's own bookkeeping pod, exports nothing and does not count. With
  // the series missing the left side is empty and every result reads
  // "unexplained", which is the label to see when the explanation is unknown.
  //
  // Multiplying by a vector of 1 leaves the rate untouched; the parentheses a
  // rule puts around its own expression are load-bearing, because `*` binds
  // tighter than the mode gate's `and`.
  obs_skip_cause = "* on () group_left (cause) (label_replace(vector(1) and on () (sum(changes(argo_workflows_video_pipeline_heavy_step_seconds[10m])) > 4), \"cause\", \"pipeline\", \"\", \"\") or on () label_replace(vector(1), \"cause\", \"unexplained\", \"\", \"\"))"
  // The same for the rule that reads an hour: a quarter of the hour with a
  // heavy step running.
  obs_skip_cause_1h = "* on () group_left (cause) (label_replace(vector(1) and on () (sum(changes(argo_workflows_video_pipeline_heavy_step_seconds[1h])) > 14), \"cause\", \"pipeline\", \"\", \"\") or on () label_replace(vector(1), \"cause\", \"unexplained\", \"\", \"\"))"
  // The clause a skip rule's summary ends on, read off that label.
  obs_skip_cause_note = "{{ if eq $labels.cause \"pipeline\" }}while a heavy pipeline step is running{{ else }}with no heavy pipeline step running{{ end }}"

  // Relay-side variant of the mode gate, for the playout rules. Keyed on the
  // mediamtx component rather than obs: mediamtx is up in both dark and live,
  // and no console mode runs mediamtx without playout, so this arms a playout
  // rule exactly when playout is running AND has a relay to publish into. The
  // chat-map mode is the reason it isn't keyed on playout itself — there playout
  // runs with mediamtx scaled to 0, so it has no publish target and its playhead
  // isn't expected to advance.
  relay_mode_gate = "and on (service_platform) (console_platform_component_up{component=\"mediamtx\", deployment_environment=\"prod-1\"} > 0)"

  // Every console component a mode gate above keys on. The gate-health deadman
  // generates one absent() canary per entry, so a gate keyed on a new component
  // gains its own canary by being added here — the two can't drift into the
  // state where a gate silently un-arms because nothing watches its component.
  gated_components = ["obs", "mediamtx"]

  // Stack URL, for the `link` annotations that deep-link a rule at the panel
  // that answers it. Same lookup the provider block uses rather than a
  // hardcoded host, so a stack move doesn't leave dead links in Discord.
  grafana_url = lookup(local.grafana_creds, "GRAFANA_CLOUD_URL", "")

  // The panel that plots the silent-disconnect recovery counter both watchdog
  // rules below fire on.
  watchdog_panel_link = "[recoveries](${local.grafana_url}/d/tripbot-service-health/?viewPanel=46)"

  // Unresolved prod tripbot issues. A watchdog whose recovery keeps failing
  // leaves its trace here and nowhere else — through the 9h41m outage on
  // 2026-08-05 Sentry was the only signal at all.
  tripbot_sentry_link = "[sentry](https://a-dana-life.sentry.io/issues/?environment=prod-1&query=is%3Aunresolved+project%3Atripbot)"

  // Restart counts for the platform namespaces the control-plane-health rules
  // count over. The alert reports how many containers bounced; this is where
  // you see which ones, which is the first thing you want to know.
  control_plane_restarts_link = "[restarts](${local.grafana_url}/explore?left=%7B%22queries%22:%5B%7B%22expr%22:%22max%20by%20(namespace,%20pod,%20container)%20(increase(kube_pod_container_status_restarts_total%7Bnamespace%3D~%5C%22kube-system%7Ccnpg-system%7Cmonitoring%7Cburrito-system%7Cargocd%7Cexternal-secrets%7Ctailscale%5C%22%7D%5B1h%5D))%22%7D%5D%7D)"

  // etcd's WAL fsync p99 — the disk latency the control-plane-health rules are
  // downstream of. The alert says the fsyncs are slow; this is where you see
  // the shape of the tail and whether it lines up with a CI burst.
  etcd_fsync_link = "[fsync](${local.grafana_url}/explore?left=%7B%22queries%22%3A%5B%7B%22expr%22%3A%22sum%28increase%28etcd_disk_wal_fsync_duration_seconds_bucket%7Ble%3D%5C%22%2BInf%5C%22%7D%5B1h%5D%29%29%20-%20sum%28increase%28etcd_disk_wal_fsync_duration_seconds_bucket%7Ble%3D%5C%221.024%5C%22%7D%5B1h%5D%29%29%22%7D%5D%7D)"

  // The CI runners row on platform-services, which plots the queue depth and
  // the runner pool against node reboots. The alert says CI is stuck; this is
  // where you see whether the box bounced underneath it.
  ci_runners_panel_link = "[runners](${local.grafana_url}/d/platform-services/?viewPanel=601)"
  # Dashboard 12's "DB latency p95 by operation" and "Command latency p95 by
  # command" panels, for the app-latency rules.
  db_latency_panel_link      = "[db latency](${local.grafana_url}/d/app-latency/?viewPanel=16)"
  command_latency_panel_link = "[command latency](${local.grafana_url}/d/app-latency/?viewPanel=6)"
  # Dashboard 10, for the two connection-pool rules.
  db_pool_dashboard_link = "[postgres pool](${local.grafana_url}/d/postgres-pool/)"

  // The output frame-rate panel on the stream-health board, beside the
  // stream-state and encoder panels the encoder-wedged rule reads alongside.
  // Responders want to see when the frames flattened before bouncing the pod.
  obs_frames_link = "[frames](${local.grafana_url}/d/stream-health/?viewPanel=33)"

  // The obs container's decoder complaints, on the same Loki matchers the
  // decode-error rule counts. OBS's own counters stay clean through a corrupt
  // feed, so these log lines are the only place the failure is visible — and
  // the alert asks the responder to compare the two platforms' obs logs, which
  // is this query with the platform selector dropped.
  //
  // jsonencode + urlencode rather than a hand-escaped literal: Explore's left
  // parameter is JSON and a LogQL matcher is mostly quotes.
  obs_decode_errors_link = "[obs logs](${local.grafana_url}/explore?left=${urlencode(jsonencode({
    queries = [{
      refId      = "A"
      datasource = { type = "loki", uid = data.grafana_data_source.loki.uid }
      expr       = "{namespace=\"prod-1\", container=\"obs\"} |~ \"Missing reference picture|reference picture missing|mmco: unref|co located POCs\""
    }]
    range = { from = "now-1h", to = "now" }
  }))})"
}

// Discord contact point + root notification policy. Wires every alert in this
// file (plus anything else terraform adds to the org) to the same Discord
// channel tripbot's reportCmd posts to.
//
// grafana_notification_policy is a singleton — there's exactly one root policy
// per Grafana Cloud org, and applying this makes terraform own it. Edits in
// the UI will drift and be reverted on the next apply; add sub-policies here,
// not in the UI.
//
// title/message override Grafana's defaults, which render the full label set,
// the query-refid values (`A=1 C=1`) and four boilerplate links — on a phone
// that buries the one sentence worth reading. The push preview shows the
// message content only (the embed carrying the rule link isn't in the
// preview), so the content has to stand alone: one line per firing alert,
// summary annotation plus the platform it broke on, nothing else. Keep the
// summary annotations short for the same reason — the template can only be as
// brief as the sentence it's handed.
//
// A rule may also set a `link` annotation to append somewhere worth opening
// first — a dashboard panel, a Sentry search. Written as Discord-masked
// markdown (`[label](url)`) so it costs one word on the line rather than a
// wrapped URL; the rule owns the label because only the rule knows what is
// worth looking at. Optional by design: most alerts read fine without one, and
// a link on every rule would undo the terseness this template exists for.
resource "grafana_contact_point" "discord_alerts" {
  name = "discord-alerts"

  discord {
    url                     = data.aws_ssm_parameter.discord_alerts_webhook.value
    use_discord_username    = false // use the webhook's configured username
    disable_resolve_message = false

    title   = "{{ .GroupLabels.alertname }}"
    message = <<-EOT
      {{ range .Alerts.Firing }}🔴 {{ .Annotations.summary }}{{ with .Labels.service_platform }} — {{ . }}{{ end }}{{ with .Annotations.link }} · {{ . }}{{ end }}
      {{ end }}{{ range .Alerts.Resolved }}✅ {{ .Annotations.summary }}{{ with .Labels.service_platform }} — {{ . }}{{ end }}
      {{ end }}
    EOT
  }
}

// Independent critical-alert path. A plain webhook POST to an ntfy.sh topic so
// a dead Discord webhook (the 2026-06-15 failure) can't black-hole the page —
// this transport shares no failure domain with Discord. Receives severity=
// critical firings (escalation) + the notification-delivery-failure alert.
//
// `payload` replaces the whole request body, which is what makes this readable:
// posted to a topic URL, ntfy renders the body verbatim as the message, so
// Grafana's default webhook JSON arrived as a wall of escaped braces. The
// template is the Discord one minus the `link` annotation — ntfy has no masked
// markdown, so a link would arrive as a wrapped URL and cost more than it buys.
//
// `headers` are static strings (Grafana does not template them), so the rule
// name can't ride in `X-Title` the way it does in the Discord title — it leads
// the body instead. Priority is fixed at urgent because this route only ever
// carries criticals; that also means a *resolved* critical arrives just as
// loudly, which is the trade for one contact point rather than two.
resource "grafana_contact_point" "ntfy_critical" {
  name = "ntfy-critical"

  webhook {
    url                     = data.aws_ssm_parameter.ntfy_critical_webhook.value
    http_method             = "POST"
    disable_resolve_message = false

    headers = {
      "Content-Type" = "text/plain"
      "X-Title"      = "A Dana Life — critical"
      "X-Priority"   = "urgent"
      "X-Tags"       = "rotating_light"
    }

    payload {
      template = <<-EOT
        {{ .GroupLabels.alertname }}
        {{ range .Alerts.Firing }}🔴 {{ .Annotations.summary }}{{ with .Labels.service_platform }} — {{ . }}{{ end }}
        {{ end }}{{ range .Alerts.Resolved }}✅ {{ .Annotations.summary }}{{ with .Labels.service_platform }} — {{ . }}{{ end }}
        {{ end }}
      EOT
    }
  }
}

// Good news to the phone: the same ntfy topic as ntfy_critical, at default
// priority, so a crowd arriving buzzes once instead of paging. Fed only by
// rules labelled notify=good-news (the good_activity group).
resource "grafana_contact_point" "ntfy_good_news" {
  name = "ntfy-good-news"

  webhook {
    url                     = data.aws_ssm_parameter.ntfy_critical_webhook.value
    http_method             = "POST"
    disable_resolve_message = true // the crowd leaving needs no push

    headers = {
      "Content-Type" = "text/plain"
      "X-Title"      = "A Dana Life — good news"
      "X-Priority"   = "default"
      "X-Tags"       = "tada"
    }

    payload {
      template = <<-EOT
        {{ range .Alerts.Firing }}🎉 {{ .Annotations.summary }}
        {{ end }}
      EOT
    }
  }
}

// Deadman heartbeat sink. Grafana POSTs to this healthchecks.io ping URL on the
// repeat interval (driven by the always-firing DeadMansSwitch rule); if the
// pings stop, healthchecks.io fires via its own channel. The whole point is
// that this path is OUTSIDE Grafana, so it catches the failures Grafana can't
// self-report (engine stuck, egress dead, token lapsed, Cloud outage).
resource "grafana_contact_point" "healthchecks_deadman" {
  name = "healthchecks-deadman"

  webhook {
    url                     = data.aws_ssm_parameter.healthchecks_deadman_ping.value
    http_method             = "POST"
    disable_resolve_message = true // every POST is just a ping; resolve pings add nothing
  }
}

// Mute timing that covers the whole week except one hour: Monday 14:00–15:00
// UTC. A route that references it delivers nothing outside that hour, and
// inside it Alertmanager sends whatever is still firing — a muted notification
// is dropped without being logged as sent, so the next group flush after the
// window opens goes out. With the route's 1h repeat_interval that is one
// message per alert per week: a weekly digest of the kept-but-noisy rules
// (labelled mute=true), which stay evaluating and visible in the Alerting UI
// the rest of the time. Anything that fires and resolves between Mondays is
// never pushed, which is the point of muting it.
resource "grafana_mute_timing" "weekly_digest" {
  name = "muted-except-monday-digest"

  intervals {
    weekdays = ["tuesday:saturday", "sunday"]
  }
  intervals {
    times {
      start = "00:00"
      end   = "14:00"
    }
    weekdays = ["monday"]
  }
  intervals {
    times {
      start = "15:00"
      end   = "24:00"
    }
    weekdays = ["monday"]
  }
}

resource "grafana_notification_policy" "root" {
  // Default receiver: everything that doesn't match a child route below
  // (i.e. warnings) goes to Discord, same as before.
  contact_point = grafana_contact_point.discord_alerts.name

  // Sane defaults from Grafana's UI: group by folder + alertname so related
  // firings batch, wait briefly before sending so a noisy burst collapses,
  // re-notify hourly for things that stay broken.
  group_by        = ["grafana_folder", "alertname"]
  group_wait      = "30s"
  group_interval  = "5m"
  repeat_interval = "1h"

  // Deadman route FIRST, continue=false: the always-firing DeadMansSwitch rule
  // (labelled deadman=true, no severity) goes ONLY to healthchecks.io and never
  // pollutes Discord. repeat_interval drives the heartbeat cadence — healthchecks
  // should use a grace window comfortably above this (e.g. period 5m / grace 13m).
  policy {
    matcher {
      label = "deadman"
      match = "="
      value = "true"
    }
    contact_point   = grafana_contact_point.healthchecks_deadman.name
    continue        = false
    group_by        = ["alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "5m"
  }

  // Rule evaluation errors (exec_err_state = "Error") arrive as
  // alertname=DatasourceError carrying the rule's own labels, severity included,
  // so a Grafana Cloud query-path outage would page every critical rule at once.
  // That storm is what exhausts ntfy.sh's free daily quota, leaving the phone
  // dark for the real page that follows. Critical errors go to Discord only,
  // ahead of the critical routes; Grafana itself being down is the
  // healthchecks.io deadman's job, not ntfy's. Errors on warnings already route
  // the way their rule does.
  policy {
    matcher {
      label = "alertname"
      match = "="
      value = "DatasourceError"
    }
    matcher {
      label = "severity"
      match = "="
      value = "critical"
    }
    contact_point   = grafana_contact_point.discord_alerts.name
    continue        = false
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "1h"
  }

  // Criticals escalate to the independent ntfy path. continue=true so the next
  // sibling (the Discord copy below) also fires — a matched child suppresses the
  // default receiver, so criticals must be re-routed to Discord explicitly to
  // land in both places. group_wait is short so a page isn't delayed.
  policy {
    matcher {
      label = "severity"
      match = "="
      value = "critical"
    }
    contact_point   = grafana_contact_point.ntfy_critical.name
    continue        = true
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "10s"
    group_interval  = "5m"
    repeat_interval = "30m"
  }

  // The Discord copy of criticals (see note above). continue=false ends routing.
  policy {
    matcher {
      label = "severity"
      match = "="
      value = "critical"
    }
    contact_point   = grafana_contact_point.discord_alerts.name
    continue        = false
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "1h"
  }

  // Muted-but-kept alerts (labelled mute=true): the two frame-skip early
  // warnings. Each fires often enough, with no per-firing action, that a push
  // per firing is noise — routine iGPU contention on the shared single-node
  // minipc. The rules are kept (still visible and firing in the Alerting UI,
  // and still the place to look when the sustained escalation above them does
  // page), and the route delivers them once a week: the mute timing opens for
  // one hour on Monday, so whatever is still firing then reaches Discord as a
  // digest, and nothing that fired and cleared in between ever does. A muted
  // rule that has been firing for three weeks unseen is how the youtube/tags
  // drift went unnoticed; the weekly line is the fix for that.
  // continue=false so it never falls through to the Discord default receiver.
  policy {
    matcher {
      label = "mute"
      match = "="
      value = "true"
    }
    contact_point   = grafana_contact_point.discord_alerts.name
    continue        = false
    mute_timings    = [grafana_mute_timing.weekly_digest.name]
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "1h"
  }

  // Good activity (notify=good-news) pushes to the phone at default priority,
  // then continues to the Discord copy below, the same pair as criticals. A
  // 6h repeat so a long busy evening is one buzz, not one an hour. These
  // routes sit last so adding them shifts no existing route's position. A
  // broken rule's DatasourceError carries the same label and goes to Discord only.
  policy {
    matcher {
      label = "notify"
      match = "="
      value = "good-news"
    }
    matcher {
      label = "alertname"
      match = "!="
      value = "DatasourceError"
    }
    contact_point   = grafana_contact_point.ntfy_good_news.name
    continue        = true
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "6h"
  }

  policy {
    matcher {
      label = "notify"
      match = "="
      value = "good-news"
    }
    contact_point   = grafana_contact_point.discord_alerts.name
    continue        = false
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "6h"
  }

  // Notices (severity=notice): worth knowing, nothing to do today — a budget
  // running hot. Discord like a warning, repeated daily rather than hourly,
  // since the answer will be the same until the month turns. The console
  // keeps this severity off the phone. Last, for the same reason as above.
  policy {
    matcher {
      label = "severity"
      match = "="
      value = "notice"
    }
    contact_point   = grafana_contact_point.discord_alerts.name
    continue        = false
    group_by        = ["grafana_folder", "alertname"]
    group_wait      = "30s"
    group_interval  = "5m"
    repeat_interval = "1d"
  }
}

// Go-runtime alert rules — catches the two leak shapes most likely to
// bite the bot in production: an unbounded climb in goroutine count
// (a stuck-goroutine leak) and sustained heap growth (a memory leak
// holding references that never get collected). Lives in its own rule
// group so it can be toggled independently of stream-health.
//
// tripbot and onscreens-server push the OTel-runtime names over OTLP
// (go_goroutine_count, go_memory_used_bytes). platform-gateway is scraped
// and exposes the Prometheus Go collector's (go_goroutines,
// go_memstats_heap_inuse_bytes), with no service_name, so its branch of
// each expression copies `job` (gateway-<platform>) into service_name.
resource "grafana_rule_group" "go_runtime" {
  name             = "go-runtime"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Go: goroutine count high"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Goroutine count above 10000 for 10m"
      description = "Sustained goroutine count > 10000 on a tripbot or gateway service usually indicates a goroutine leak (a worker started per-request that never returns, a missing ctx-cancel, etc.). Open the Go runtime row on the affected service's Service Health dashboard and pull a goroutine profile from Pyroscope to find the leak site."
    }
    labels = {
      severity = "warning"
      service  = "{{ $labels.service_name }}"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_name) (go_goroutine_count{service_name=~\"tripbot|onscreens-server\"}) or max by (service_name) (label_replace(go_goroutines{job=~\"gateway-.+\"}, \"service_name\", \"$1\", \"job\", \"(.+)\"))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [10000] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "Go: heap growing without bound"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Heap grew by more than 100 MB over the last hour"
      description = "Sustained heap growth without bound suggests a memory leak — references being held that never get collected. Open the Go runtime row on the affected service's Service Health dashboard and pull a heap profile (alloc_space + inuse_space) from Pyroscope to find what's accumulating."
    }
    labels = {
      severity = "warning"
      service  = "{{ $labels.service_name }}"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_name) (go_memory_used_bytes{service_name=~\"tripbot|onscreens-server\"}) - max by (service_name) (go_memory_used_bytes{service_name=~\"tripbot|onscreens-server\"} offset 1h)) or (max by (service_name) (label_replace(go_memstats_heap_inuse_bytes{job=~\"gateway-.+\"}, \"service_name\", \"$1\", \"job\", \"(.+)\")) - max by (service_name) (label_replace(go_memstats_heap_inuse_bytes{job=~\"gateway-.+\"} offset 1h, \"service_name\", \"$1\", \"job\", \"(.+)\")))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [100000000] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Host-storage alerts — /var/mnt/data, the minipc's internal Samsung 9100 PRO
// NVMe (nvme1n1), holds every durable PV: prod+stage Postgres, NATS JetStream,
// VictoriaMetrics, the dashcam corpus mirror. If the drive stops answering, xfs
// shuts the filesystem down and every service on it logs "input/output error".
// This alerts off Loki rather than the pod-state KSM metrics on purpose: those
// series are dropped by the Mimir active-series cap (see the metrics-budget
// note below), but logs ride a separate, uncapped path. severity = critical so
// it escalates to ntfy (phone) as well as Discord.
// A kubelet stat of a stale NFS volume reports the same words when the NAS is
// down; the NFS mount path excludes those so this stays a local-disk signal.
resource "grafana_rule_group" "host_storage" {
  name             = "host-storage"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "minipc data volume I/O fault"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "minipc data volume is throwing I/O errors (Postgres/NATS/corpus)"
      description = "A service on the minipc logged \"input/output error\", which means a filesystem under it stopped answering; if it is /var/mnt/data, prod+stage Postgres and playout are down with it. The sibling `minipc kernel: storage device lost` rule says whether the kernel saw the drive fail. Check `talosctl -n minipc.whereisdana.today get disks` first. If nvme1n1 (Samsung 9100 PRO) is listed, one `talosctl -n minipc.whereisdana.today reboot` replays the xfs log and remounts it; a reboot does NOT wipe the volume. If it is missing, or the fault returns after that reboot, the drive or its slot is failing: stop rebooting and restore onto another disk (Postgres from the CNPG archive or the hourly S3 pg_dump, the corpus from the NAS)."
    }
    labels = {
      severity = "critical"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      # Grafana reflects the model's queryType back onto this attribute at
      # refresh, so leaving it unset here reads as drift on every plan
      # (`query_type = "instant" -> null`) that an apply cannot settle. Only
      # the Loki rules in this file set queryType; the Prometheus rules omit
      # both and match.
      query_type = "instant"
      model = jsonencode({
        refId         = "A"
        expr          = "sum(count_over_time({cluster=\"adanalife-minipc\"} |= \"input/output error\" != \"kubernetes.io~nfs\" [5m]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The same fault read at the kernel, one layer upstream of the rule above.
  // That one keys on application pods logging "input/output error", which makes
  // it a fallout detector: it cannot distinguish a lost disk from an NFS hiccup,
  // and it goes NoData the moment the affected pods stop logging at all. These
  // strings come from the kernel itself: an NVMe command timeout or controller
  // reset, a block-layer read/write error on an NVMe device, and an xfs
  // shutdown. Both NVMe drives match, the boot disk included. A bare
  // `USB disconnect` is left out: no mounted volume is on USB.
  // Sourced from the `kmsg` pod's stdout (see cdk8s constructs/kmsg.py), which
  // streams `talosctl dmesg --follow --tail`.
  // Keep BOTH rules: this one is precise, the other still fires if the shipper
  // is the thing that is down.
  rule {
    name           = "minipc kernel: storage device lost"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "kernel reported an NVMe fault or an xfs shutdown on the minipc"
      description = "The minipc's kernel log carried an NVMe timeout, reset or I/O error, or an xfs shutdown. The matching line names the device: nvme1n1 is /var/mnt/data (prod+stage Postgres, playout's corpus, VictoriaMetrics, the ARC work dir), nvme0n1 is the boot disk (etcd, container images). A single timeout the controller recovers from leaves everything running; an xfs shutdown does not. Check `talosctl -n minipc.whereisdana.today get disks` first. If nvme1n1 (Samsung 9100 PRO) is listed, one `talosctl -n minipc.whereisdana.today reboot` replays the xfs log and remounts it; a reboot does NOT wipe the volume. If it is missing, or the fault returns after that reboot, the drive or its slot is failing: stop rebooting and restore onto another disk (Postgres from the CNPG archive or the hourly S3 pg_dump, the corpus from the NAS)."
    }
    labels = {
      severity = "critical"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      # queryType set for the same reason as the rule above — Grafana reflects
      # it back at refresh, and leaving it unset reads as permanent drift.
      query_type = "instant"
      model = jsonencode({
        refId         = "A"
        expr          = "sum(count_over_time({cluster=\"adanalife-minipc\", namespace=\"kmsg\"} |~ \"nvme nvme[0-9]+: .*(timeout, (aborting|reset|completion|disable)|controller is down|Disabling device|not ready)|(I/O|critical medium) error, dev nvme|log I/O error|Filesystem has been shut down\" [5m]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Capacity, the other way the data volume takes prod down. The I/O-fault rule above
  // catches the disk vanishing; these catch it filling, which has no log
  // signature at all until writes start failing. Two tiers off one ratio
  // expression: 25% warning (act this week) and 15% critical (act now).
  //
  // Ratio rather than absolute bytes so the thresholds survive a bigger disk.
  // `min()` collapses to a single series — the mount is one filesystem, and the
  // aggregation keeps the rule from multiplying if node-exporter ever reports
  // the volume under a second device label.
  //
  // node_filesystem_* is otherwise local-VictoriaMetrics-only; the two series
  // these read are allowlisted into the cloud destination explicitly
  // (k8s/monitoring/prod-1/values.yml). 30m `for` rides out the transient dips
  // a large ingest batch causes while it stages and then prunes.

  rule {
    name           = "minipc data volume filling (below 25% free)"
    for            = "30m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "minipc data volume below 25% free (2TB NVMe)"
      description = "The NVMe at /var/mnt/data backs every local-path PV on the minipc — prod + stage Postgres, NATS, VictoriaMetrics, and the ~700Gi live dashcam corpus mirror. At 25% free (~500GB of 2TB) there is still room to act, but the trend is the signal: this is the tier meant to be caught during working hours rather than at 3am. What to check, in order: `talosctl -e minipc.whereisdana.today -n minipc.whereisdana.today df` for the mount, then `du -xh --max-depth=1 /var/mnt/data` to find which local-path PV grew. The usual causes are a footage-ingest or dashcam-localize job writing an unsized batch, and Postgres WAL/log growth. Levers: stop the runaway writer job, prune the data it already wrote, and re-run the dashcam-localize sizing so the next batch is bounded. Deleting the redundant `_all` corpus mirror is NOT one — it is not redundant free space, it is the live corpus. The hourly S3 pg_dump is the backstop for Postgres data, not for staying up: at 0 bytes free the database stops accepting writes regardless."
    }
    labels = {
      severity = "warning"
      service  = "storage"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 1800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min(node_filesystem_avail_bytes{mountpoint=\"/var/mnt/data\"} / node_filesystem_size_bytes{mountpoint=\"/var/mnt/data\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [0.25] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "minipc data volume nearly full (below 15% free)"
    for            = "30m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "minipc data volume below 15% free — a full disk stops prod Postgres and the dashcam stream"
      description = "The NVMe at /var/mnt/data is under 15% free (~300GB of 2TB). When it hits zero, prod Postgres stops accepting WAL writes and the live dashcam corpus mirror stops — the stream and the bot both go down together, which is why this escalates to ntfy rather than Discord alone. Local-path claim sizes are hostPath bookkeeping and enforce nothing, so one runaway writer can consume the whole volume. What to check, in order: `talosctl -e minipc.whereisdana.today -n minipc.whereisdana.today df` for the mount, then `du -xh --max-depth=1 /var/mnt/data` to find which local-path PV grew. The usual causes are a footage-ingest or dashcam-localize job writing an unsized batch, and Postgres WAL/log growth. Levers: stop the runaway writer job, prune the data it already wrote, and re-run the dashcam-localize sizing so the next batch is bounded. Deleting the redundant `_all` corpus mirror is NOT one — it is not redundant free space, it is the live corpus. The hourly S3 pg_dump is the backstop for Postgres data, not for staying up: at 0 bytes free the database stops accepting writes regardless."
    }
    labels = {
      severity = "critical"
      service  = "storage"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 1800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min(node_filesystem_avail_bytes{mountpoint=\"/var/mnt/data\"} / node_filesystem_size_bytes{mountpoint=\"/var/mnt/data\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [0.15] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The watchdog pod's own verdict: three consecutive reads of /var/mnt/data
  // answered EIO or an empty mount (cdk8s constructs/t5_watchdog.py). It is
  // log-only, so this rule is what turns the verdict into a page. Matched on
  // the path, which leaves the network trigger's log-only line out.
  rule {
    name           = "minipc data volume unreadable"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "minipc /var/mnt/data has been unreadable for a minute"
      description = "The t5-watchdog pod read /var/mnt/data three times in a row and got an I/O error or an empty mount. Nothing reboots on its own. Check `talosctl -n minipc.whereisdana.today get disks` first. If nvme1n1 (Samsung 9100 PRO) is listed, one `talosctl -n minipc.whereisdana.today reboot` replays the xfs log and remounts it; a reboot does NOT wipe the volume. If it is missing, or the fault returns after that reboot, the drive or its slot is failing: stop rebooting and restore onto another disk (Postgres from the CNPG archive or the hourly S3 pg_dump, the corpus from the NAS)."
    }
    labels = {
      severity = "critical"
      service  = "storage"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "instant" // Grafana reflects the model's queryType back; see the data volume I/O rule
      model = jsonencode({
        refId         = "A"
        expr          = "sum(count_over_time({cluster=\"adanalife-minipc\", namespace=\"node-watchdog\"} |= \"TRIGGER (/var/mnt/data\" [5m]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Drive health from SMART (smartctl-exporter, k8s/monitoring/smartctl-exporter).
  // critical_warning is the drive's own bitmask: spare below its threshold,
  // reliability degraded, read-only mode, over temperature. Media errors alert
  // on growth, since the counter is lifetime and never clears.
  rule {
    name           = "minipc NVMe reports a health fault"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "an NVMe drive in the minipc raised a SMART critical warning or a new media error"
      description = "smartctl_device_critical_warning is non-zero, or smartctl_device_media_errors grew in the last day. The `device` label in Explore names the drive: nvme1 is the data volume (Postgres, corpus), nvme0 the boot disk (etcd). Confirm the latest Postgres base backup is fresh, then plan the replacement: this is the drive saying it is losing data or about to refuse writes."
    }
    labels = {
      severity = "critical"
      service  = "storage"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(smartctl_device_critical_warning) + max(increase(smartctl_device_media_errors[1d]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "minipc NVMe wear above 80%"
    for            = "1h"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "an NVMe drive in the minipc has used over 80% of its rated write endurance"
      description = "smartctl_device_percentage_used is the drive's own estimate of rated endurance consumed. Past 100% it usually keeps working, out of warranty and with less margin. Order a replacement, and check what is writing: `rate(node_disk_written_bytes_total[1d])` on VictoriaMetrics, where CI runners have been the largest writer."
    }
    labels = {
      severity = "warning"
      service  = "storage"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(smartctl_device_percentage_used)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [80] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Host lifecycle — the minipc going away and coming back.
//
// The cluster is one node, so a reboot takes prod down wholesale: every stream,
// the console, both Postgres instances. Until these rules existed nothing said
// so. The node's own restart is invisible to every other alert in this file,
// because they all watch workloads, and a workload that dies with its node and
// is recreated 90s later reads as a brief blip in a dozen unrelated places
// rather than as one event with one cause. Reading `kubectl get pod` restart
// counts by hand was the only way to see it.
//
// The two reboot rules read node_boot_time_seconds, which is allowlisted into the cloud
// destination for exactly this (k8s/monitoring/prod-1/values.yml) — node_* is
// otherwise local-VictoriaMetrics-only.
//
// Both pin job="integrations/node_exporter" and aggregate `by (instance)`.
// node-exporter is scraped twice — once by hostMetrics' integration, once by
// annotation-autodiscovery via the Service — so the metric carries two series
// per physical node reporting the same value. Pinning one job keeps a single
// physical reboot from reading as two, and `by (instance)` puts the node's name
// on the alert instead of collapsing it away, which is what makes the rules
// still make sense when the second node arrives (a matched amd64 MS-01 is the
// plan). The instance label is the node name on this job, so the Discord line
// names the box that bounced.
//
// no_data_state = OK on both, so the rules sit quiet rather than firing if the
// series is ever absent — during the window between a terraform apply and the
// k8s-monitoring sync that starts shipping the metric, and on a node so
// thoroughly down that nothing scrapes it (which the deadman covers instead).
//
// exec_err_state = OK on both, for the same reason one layer up: a query that
// fails to evaluate says Grafana Cloud's query path is unhealthy, not that the
// box bounced, and a DatasourceError titled "minipc rebooted" reads as a crash.
// Grafana losing its own query path is the deadman's job.
resource "grafana_rule_group" "host_lifecycle" {
  name             = "host-lifecycle"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  // Tier one: it bounced. Warning, not critical — a single reboot is usually
  // either deliberate (`talosctl reboot`, the documented recovery for a T5 I/O
  // fault) or already self-healed by the time it's read. It fires for ~15
  // minutes after each boot and then resolves on its own.
  //
  // Deliberate reboots firing this is intended, not noise: the alert answers
  // "did the box restart", and an operator who just typed the reboot has the
  // context to ignore one Discord line. The alternative — suppressing planned
  // reboots — needs a signal for intent that doesn't exist.
  rule {
    name           = "minipc rebooted"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "OK"

    annotations = {
      summary     = "minipc booted within the last 15m — prod restarted with it"
      description = "The mini-PC's kernel boot timestamp is under 15 minutes old, so the single-node cluster restarted and took every prod workload with it: both streams, the console, prod + stage Postgres. If this was a deliberate `talosctl reboot`, nothing to do — it clears itself in 15m. If it was not, the box crashed: check `talosctl -e minipc.whereisdana.today -n minipc.whereisdana.today dmesg` and the kernel log captured onto the Synology, then look for the sibling \"rebooting repeatedly\" alert to see whether this is one event or a loop. Expect OBS pods to be left behind in Failed/UnexpectedAdmissionError — the i915 device plugin re-registers after kubelet re-admits them; the ReplicaSet makes a fresh pod and the stream returns without help."
    }
    labels = {
      severity = "warning"
      service  = "host"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min by (instance) (time() - node_boot_time_seconds{job=\"integrations/node_exporter\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [900] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Tier two: it's looping. Critical, so it escalates to ntfy — this is the
  // shape that needs a human now, and the shape the tier-one warning hides,
  // because each individual bounce looks survivable and self-healing.
  //
  // `changes()` over the boot timestamp is the reboot count: the gauge holds
  // one value between boots and steps to a new one at each, so a change is a
  // boot. More than one in 6h is not maintenance.
  //
  // Sized against the 2026-08-23 storm, which put 14 reboots into one day in
  // bursts — four around 03:00, five across 13:00-14:35, five more 16:00-17:23
  // — after 35 days of continuous uptime. Any 6h window in that day scores
  // 4-5, well clear of the threshold, while the ordinary case (a deliberate
  // reboot, or a one-off crash) scores exactly 1 and stays quiet.
  rule {
    name           = "minipc rebooting repeatedly"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "OK"

    annotations = {
      summary     = "minipc has rebooted more than once in 6h — crash loop, prod is flapping"
      description = "More than one kernel boot in the last 6 hours on the single node that runs everything. This is not maintenance: the box is crash-looping and prod goes down on every cycle, so the streams flap and both Postgres instances take an unclean stop each time. First: `pg_dump` prod before anything else, because repeated unclean stops are how a database gets lost. Then read the cause — `talosctl -e minipc.whereisdana.today -n minipc.whereisdana.today dmesg` only survives if the panic was written out, so prefer the kernel log shipped to the Synology, which persists across the reboot. Node memory pressure was measured and ruled out during the 2026-08-23 storm (15-17 GiB free throughout); a hard power/thermal fault and the USB-attached T5 dropping the bus are the live theories. The UPS monitor in the `ups` namespace records whether input power dipped."
    }
    labels = {
      severity = "critical"
      service  = "host"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 21600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (instance) (changes(node_boot_time_seconds{job=\"integrations/node_exporter\"}[6h]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Tier three: what the reboot cost. The two rules above answer "did the box
  // restart"; neither says whether anything was lost when it did. tripbot
  // counts, two minutes after each boot, the platform's login events from
  // before this process started that no logout ever paired
  // (cmd/tripbot/opsevents.go) — a graceful exit pairs every session and
  // reports 0, and anything else names how many viewers had in-flight miles
  // discarded. The two-minute delay is what keeps a rolling update's draining
  // pod from reading as an orphan.
  //
  // The gauge is set once per boot and then held for the life of the pod, so
  // this rule stays firing until a later boot reports a clean exit. That is
  // the intended shape rather than a stuck alert: the orphaned rows are still
  // orphaned, and the reading is a fact about data on disk rather than a
  // transient. for = 0 because the value never flaps — it is written once.
  //
  // No platform gate. A parked platform's tripbot still runs and still loses
  // sessions on an ungraceful exit, and the loss is in the same events table
  // either way.
  rule {
    name           = "tripbot: the last exit left sessions without a logout"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.service_platform }} tripbot booted to {{ $value }} orphaned sessions — that many viewers lost in-flight miles"
      description = "tripbot_orphaned_sessions on {{ $labels.service_platform }} is above zero: the previous process exited without writing a logout for every open session, so those viewers' in-flight miles were discarded. The count is taken two minutes after boot and covers only sessions opened before this process started. Correlate with the sibling reboot rules first — if the node bounced, this is its cost and there is nothing to fix beyond knowing the number. If it did not, the pod was killed some other way (OOM, an ungraceful rollout, a liveness kill) and that is the thing to chase: `kubectl --context admin@adanalife-minipc -n prod-1 describe pod -l app=tripbot-{{ $labels.service_platform }}` names the last termination reason. The gauge holds its value for the life of the pod, so this resolves at the next boot that reports a clean exit rather than on its own."
    }
    labels = {
      severity = "warning"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (tripbot_orphaned_sessions{service_name=\"tripbot\", deployment_environment=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Memory, the node's other finite thing. One box runs prod, stage and the CI
  // runners, with no swap, so a node short of memory answers with the kernel
  // OOM killer or a kubelet eviction — and which pod pays is not ours to pick.
  //
  // MemAvailable over MemTotal rather than "used": available counts page cache
  // the kernel can give back, which is the number an OOM decision turns on.
  // `min()` because two scrape jobs carry the same node's series. 10% for 15m
  // sits just under the worst 15 minutes of December 2026 (10.7% available),
  // so it stays quiet through a CI burst and fires on anything worse.
  //
  // node_memory_* is otherwise local-VictoriaMetrics-only; the two series this
  // reads are allowlisted into the cloud destination explicitly
  // (k8s/monitoring/prod-1/values.yml).
  rule {
    name           = "minipc short of memory (below 10% available)"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "OK"

    annotations = {
      summary     = "minipc has had under 10% of its memory available for 15m"
      description = "Available memory on the mini-PC has been under 10% of total (about 3.3 GB of 33) for 15 minutes. The node has no swap: the next thing that grows gets OOM-killed or evicted, and prod, stage and the CI runners all share this one box. Find what grew with `kubectl --context admin@adanalife-minipc top pods -A --sort-by=memory`, and read the memory panels on the Node Exporter Full dashboard for when it started (the full series is in the VictoriaMetrics datasource). The usual tenants at the top are kube-apiserver, the prod cv-responder, an ARC runner mid-job and the OBS pods. Levers: let a CI pile-up drain, stop a runaway batch job, park a stage workload. A pod that climbs steadily over days is a leak, and that pod's memory limit is the fix."
    }
    labels = {
      severity = "warning"
      service  = "host"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min(node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [0.10] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# UPS health — the Synology is the NUT *server* and the mini-PC only a client,
# so the whole cluster's power protection depends on a box that is not the one
# running the workloads. When the Synology goes away, `ups-monitor` keeps
# running and keeps polling; it just gets nothing back, and the stage-2
# automatic shutdown that has been armed since 2026-07-06 has no input to act
# on. A mains event during that window takes prod and stage Postgres down
# uncleanly instead of shutting them down in order.
#
# This has now happened twice with no alert of any kind: ~10 h on 2026-08-23
# and 29.5 h from 2026-09-03 18:48Z, the second found by hand only because an
# NFS mount failed. Both recovered on their own, which is exactly why they need
# an alert — a fault that heals itself before anyone looks is indistinguishable
# from one that never happened, and the UPS was blind for both windows.
#
# ponytail: this watches reachability only, which is the cheap half. Alerting
# on the NAS's `eth3` link-state transitions (34,260 of them, the suspected
# cause) needs a log feed off the NAS itself and is still an open question.
resource "grafana_rule_group" "ups_health" {
  name             = "ups-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  // no_data (no lines at all) is the ups-monitor Deployment being down, not the
  // Synology — a different fault with a different fix, so it is not this rule's
  // job to claim it.
  rule {
    name           = "UPS: the NUT server is unreachable"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "ups-monitor has been unable to reach the NUT server on the Synology for 20 minutes"
      description = "The reader in the `ups` namespace polls the Synology's NUT server every 30s and has been logging `ups.status=UNREACHABLE` rather than a real status. While this holds, the mini-PC has no view of mains power or battery charge, and the armed stage-2 shutdown cannot fire — so a power cut ends in an unclean stop of both prod and stage Postgres instead of an ordered shutdown. The streams themselves are unaffected: nothing in the live path touches the NAS. Check the Synology first — ping it, then DSM/SSH; both previous occurrences (2026-08-23, 2026-09-03) had it wholly unreachable rather than the NUT daemon alone, and a power-button safe-shutdown plus power-on recovered the second. `kubectl -n ups logs deploy/ups-monitor` shows the poll results, and the same lines in Loki answer whether it has been flapping or is simply down."
    }
    labels = {
      severity = "warning"
      service  = "ups"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "instant" // Grafana reflects the model's queryType back; see the data volume I/O rule
      // Backtick raw string: a double-quoted LogQL string would process escapes.
      model = jsonencode({
        refId         = "A"
        expr          = "sum(count_over_time({namespace=\"ups\", container=\"ups-monitor\"} |= `ups.status=UNREACHABLE` [10m]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      // >10 of the ~20 polls in the window, so a single missed poll or a brief
      // link flap stays quiet; combined with for=10m the page lands ~20 min in.
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [10] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Metrics-budget alerts — one fires when Grafana Cloud's tenant-side count of
// active series climbs toward the free-tier hard cap (15000), the other when
// the month's log volume is on pace to pass the included volume. Routes to the
// shared discord-alerts contact point.
//
// History: on 2026-05-25 we crossed the 15000 cap and started getting
// err-mimir-max-active-series rejections, which lost samples permanently
// (Alloy retries → err-mimir-too-far-in-past). Cardinality cut in
// [infra#575](https://github.com/adanalife/infra/pull/575/changes) brought us
// back under, but the only signal was a billing email. This alert closes
// that gap. Threshold was originally 12000 (3000 headroom) but the
// post-launch steady-state baseline settled around 12-13K and paged
// continuously — raised to 14000 (1000 headroom) on 2026-05-26 so the
// alert signals genuine drift toward the cap rather than the normal load.
resource "grafana_rule_group" "metrics_budget" {
  name             = "metrics-budget"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Grafana Cloud: approaching free-tier active-series cap"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Active series > 14000 for 15m (free-tier hard cap is 15000)"
      description = "Grafana Cloud free tier ingests up to 15000 active series; beyond that, samples are rejected (err-mimir-max-active-series). At 14000+ for 15m there's ~1000-series of headroom — schedule a cardinality cut before ingestion starts failing. Check `topk(30, count by (__name__) ({__name__=~\".+\"}))` for the top contributors."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.usage.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(grafanacloud_instance_active_series)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [14000] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Logs budget: month-to-date log volume projected linearly to month end,
  // as a fraction of the plan's included volume (50 GB). Grafana Cloud stops
  // ingesting once the included volume is spent, and on 2026-10-23 that meant
  // eight days of refused pushes with no log at all; replayed over October this
  // expression crosses 1 on the 20th. Days 1-4 are skipped because a
  // projection from a day or two of data swings on one noisy afternoon.
  // A notice: early on the answer is "trim a noisy stream sometime this
  // month", so it stays off the phone. The rule after it is the urgent one.
  rule {
    name           = "Grafana Cloud: logs on pace to exceed the monthly included volume"
    for            = "6h"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Log volume is on pace for {{ humanizePercentage $values.A.Value }} of the monthly included volume"
      description = "At this month's rate Grafana Cloud's log volume passes the included 50 GB before month end, and ingestion stops once it does: Loki refuses every push until the monthly reset, so new logs are lost, not delayed. Find the stream that grew with `topk(10, sum by (namespace, container) (bytes_over_time({cluster=~\".+\"}[1h])))` in Explore, then drop or sample it in Alloy."
    }
    labels = {
      severity = "notice"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.usage.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max(grafanacloud_org_logs_usage) / max(grafanacloud_org_logs_included_usage) * days_in_month() / day_of_month()) and on() (day_of_month() >= 5)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Logs budget, urgent: nine tenths of the included volume is already spent,
  // whatever the projection said. At December 2026's pace (about 1.6 GB a
  // day) that leaves three days before Loki starts refusing pushes.
  rule {
    name           = "Grafana Cloud: log volume is within a tenth of the monthly cap"
    for            = "1h"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ humanizePercentage $values.A.Value }} of the monthly included log volume is spent"
      description = "Grafana Cloud stops ingesting logs once the included 50 GB is spent, and Loki then refuses every push until the monthly reset: new logs are lost, not delayed. Find the biggest streams with `topk(10, sum by (namespace, container) (bytes_over_time({cluster=~\".+\"}[1h])))` in Explore and drop or sample them in Alloy now."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.usage.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(grafanacloud_org_logs_usage) / max(grafanacloud_org_logs_included_usage)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0.9] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Scrape health — the difference between "the thing an alert watches is broken"
// and "nobody could look at the thing".
//
// Every rule in this file that reads a *scraped* series sets no_data_state =
// "OK" or "Alerting", and either choice is a guess when the scrape itself is
// down: OK hides a real fault, Alerting invents one. On 2026-09-01 both
// pitr-health rules fired against a verifiably healthy Postgres because the
// default-deny NetworkPolicy in prod-1-data had no rule admitting the
// monitoring namespace, so alloy's scrape of the CNPG exporter on :9187 was
// dropped and every cnpg_* series was simply absent (infra#1106). The rules
// were correct, the data was missing, and nothing said so.
//
// `up` is the discriminator, and it works precisely because a netpol drop is
// not a discovery failure: alloy still finds the pod from its annotations, so
// the target exists and reports up = 0. That is a positive signal, which is why
// this is an `up == 0` rule and not an absent() one — absent() would need one
// rule per target and would still miss the case where discovery works.
//
// Grouped by job/namespace/pod so a rolled pod resolves by its series going
// away rather than by recovering. for = 15m and severity warning deliberately:
// the minipc's NVMe fault restarts leader-elected pods in bursts, and a
// tighter/louder rule here would page on that instead of on blindness.
resource "grafana_rule_group" "scrape_health" {
  name             = "scrape-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Monitoring: a scrape target is unreachable"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "alloy cannot scrape {{ $labels.job }} in {{ $labels.namespace }}"
      description = "up{job=\"{{ $labels.job }}\"} has been 0 for 15m on pod {{ $labels.pod }} — the target was discovered but every scrape of it failed, so any alert or dashboard reading that job's metrics is now blind rather than green. Treat every no-data verdict from that job as unknown until this clears. Most likely a NetworkPolicy: the *-data namespaces are default-deny, so a new exporter port needs an explicit rule admitting the monitoring namespace (infra#1106 is the worked example). Otherwise check the pod is up and its metrics port still matches its prometheus.io/port annotation. no_data is OK here because an absent `up` means the target was never discovered at all, which is a scrape-config problem rather than a reachability one."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min by (job, namespace, pod) (up)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The OTLP receiver every app pushes through. Same "nobody could look at the
  // thing" shape as the rule above, one layer up: tripbot, onscreens, playout,
  // the console and the gateway all export to k8s-monitoring-alloy-receiver, so
  // if it is down all five go quiet at once in VictoriaMetrics and in the cloud,
  // and the SDKs give up retrying long before it comes back. Without this rule
  // that reads exactly like every app stopping at the same moment.
  //
  // kube-state-metrics' Deployment gauge rather than the receiver's own health:
  // the Alloy pods publish no metrics anywhere (no otelcol_* family exists in
  // either store, and nothing scrapes them), so there is no `up` series to read.
  // The gauge reaches the cloud only because the keep-regex in
  // k8s/monitoring/prod-1/values.yml names it.
  //
  // Threshold is < 1, not < 2: the Deployment runs two replicas, and one of them
  // restarting is a self-healing blip the surviving replica absorbs. This fires
  // only when nothing is accepting OTLP. no_data is Alerting because absence of
  // the gauge means kube-state-metrics is gone too, which is a wider blindness
  // than the one being watched for.
  rule {
    name           = "Monitoring: the OTLP receiver has no running pod"
    for            = "5m"
    condition      = "C"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "alloy-receiver is down — every app's telemetry is being dropped"
      description = "k8s-monitoring-alloy-receiver has had zero available replicas for 5m. It is the single OTLP endpoint tripbot, onscreens, playout, tripbot-console and platform-gateway export to, so all five are currently emitting nothing to VictoriaMetrics or to Grafana Cloud, and the OTEL SDKs drop what they cannot deliver rather than buffering it — the gap will be permanent. Every alert reading a pushed series (obs_*, tripbot_*, playout_*, console_*) is blind until this clears; treat their no-data verdicts as unknown, not healthy. Check the receiver pods in the monitoring namespace, then the alloy-operator that manages them. No data fires this rule too: the gauge is kube-state-metrics', so its absence means the cluster metrics pipeline is down as well."
    }
    labels = {
      severity = "critical"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(kube_deployment_status_replicas_available{namespace=\"monitoring\", deployment=\"k8s-monitoring-alloy-receiver\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Alerts that watch the alerting pipeline itself — the gap the 2026-06-15
// incident exposed (rules fired all night, but the Discord webhook was dead, so
// nothing was delivered). Both rules route OFF Discord by design.
resource "grafana_rule_group" "alerting_self" {
  name             = "alerting-self"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  // Deadman switch: always firing (vector(1) > 0). Routed only to the
  // healthchecks.io contact point, which Grafana pings on the repeat interval.
  // healthchecks.io alerts (via its own independent channel) if the pings stop —
  // catching whole-pipeline death that Grafana cannot self-report. no_data /
  // exec_err both Alerting so a datasource hiccup keeps it "firing" (= keep
  // pinging) rather than silently going green.
  rule {
    name           = "DeadMansSwitch"
    for            = "0s"
    condition      = "C"
    no_data_state  = "Alerting"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "Deadman heartbeat — always firing by design"
      description = "This alert is intentionally always firing; it pings healthchecks.io on the notification repeat interval. If healthchecks.io stops receiving pings, the Grafana alerting pipeline itself is down (eval engine stuck, egress blocked, API token lapsed, or a Grafana Cloud outage) and healthchecks.io will page via the independent ntfy channel. Nothing to do unless healthchecks.io fires."
    }
    labels = {
      deadman = "true"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "vector(1)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Notification-delivery failure, split by which path is broken so each one
  // pages over the path that still works. Grafana Cloud's usage datasource (the
  // org's own internal alertmanager metrics) breaks failures down by
  // `integration`: `discord` is the discord-alerts contact point, `webhook` is
  // the ntfy and healthchecks.io ones.
  //
  // Discord dead: the exact 2026-06-15 failure — the webhook was stale and every
  // push 4xx'd while the rules fired into the void. Critical, so it routes to the
  // independent ntfy path; it must NOT depend on the very delivery path that's
  // broken.
  rule {
    name           = "Grafana: alert notifications failing to deliver"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Grafana is failing to deliver alert notifications to Discord"
      description = "grafanacloud_instance_alertmanager_notifications_failed_per_integration_per_second{integration=\"discord\"} is above zero — alert pushes to the discord-alerts contact point are failing, so firings are silently not reaching their channel. Most likely a stale webhook URL. The discord-alerts contact point reads SSM /platform/discord-alerts-webhook in the core account — not the /k8s/tripbot/discord-alerts-webhook copies in stage-1/prod-1, which only feed ESO consumers. Rotate the core parameter, then run `task tf:platform:apply` so the contact point picks up the new value, and re-test. This rule is delivered via the independent ntfy path so it survives a dead Discord webhook."
    }
    labels = {
      severity = "critical"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.usage.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum(grafanacloud_instance_alertmanager_notifications_failed_per_integration_per_second{integration=\"discord\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // ntfy / healthchecks.io dead: a warning, Discord only. This must never be
  // critical — a critical routes to ntfy, so ntfy's own refusals would page
  // through ntfy and fail again, and that loop is what burned ntfy.sh's free
  // daily quota on 2026-09-29 (206 of ~830 pushes in 30 days were this rule
  // reporting its own delivery failures). Discord delivered throughout.
  rule {
    name           = "Grafana: webhook notifications failing to deliver"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Grafana is failing to deliver alert notifications to ntfy or healthchecks.io"
      description = "grafanacloud_instance_alertmanager_notifications_failed_per_integration_per_second{integration!=\"discord\"} is above zero — pushes to the ntfy-critical or healthchecks-deadman webhook contact points are failing, so the phone path or the deadman heartbeat is dark while Discord still delivers. A 429 from ntfy.sh is its free-tier daily quota: find the sender in the notification history (grafanacloud-alert-state-history, from=\"notify-history-events\") and cut the volume at the source. A 4xx on healthchecks.io is a stale ping URL (SSM in the core account, then `task tf:platform:apply`)."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.usage.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum(grafanacloud_instance_alertmanager_notifications_failed_per_integration_per_second{integration!=\"discord\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

resource "grafana_rule_group" "stream_health" {
  name             = "stream-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name            = "OBS: stream output skipping frames"
    for             = "5m"
    keep_firing_for = "10m" // bursty rate metric — hold firing through dips so it doesn't flap
    condition       = "C"
    no_data_state   = "OK"
    exec_err_state  = "Error"

    annotations = {
      summary     = "OBS stream output is skipping frames ${local.obs_skip_cause_note}"
      description = "Sustained stream-output skipped-frame rate > 0.5/s for 5m. Encoder is falling behind — check OBS CPU, encoder preset, output bitrate."
    }
    labels = {
      severity = "warning"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_platform, deployment_environment) (rate(obs_stream_output_skipped_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m])) ${local.obs_mode_gate}) ${local.obs_skip_cause}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0.5] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Encode/render-lag siblings of the stream-output rule above. These two
  // catch contention BEFORE the stream output visibly degrades: render-thread
  // skips mean OBS can't composite at the canvas framerate (GPU contention —
  // the 2026-06-11 stage-starves-prod incident showed up here), output-thread
  // skips mean the encoder lags the render thread (encoder starvation).
  // obs_stream_output_skipped_frames (above) only counts after the stream
  // output drops them — the last symptom, not the first.
  rule {
    name            = "OBS: render thread skipping frames"
    for             = "5m"
    keep_firing_for = "10m" // bursty rate metric — hold firing through dips so it doesn't flap
    condition       = "C"
    no_data_state   = "OK"
    exec_err_state  = "Error"

    annotations = {
      summary     = "OBS render thread is skipping frames ${local.obs_skip_cause_note}"
      description = "Sustained render-thread skipped-frame rate > 0.1/s for 5m. OBS can't composite at the canvas framerate — usually iGPU contention from co-tenant workloads (stage VLC/OBS, dashcam-cv) or host CPU pressure. Check intel_gpu_top on the minipc and what else is running on the node."
    }
    labels = {
      severity = "warning"
      service  = "obs"
      // Muted: fires continuously from routine iGPU contention on the shared
      // single-node minipc (co-tenant stage/video-pipeline load) with no
      // per-firing action to take. Kept (still evaluates + shows in the Alerting
      // UI) but routed through the always-on mute timing — see the mute=true
      // sub-route on grafana_notification_policy.root.
      mute = "true"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_platform, deployment_environment) (rate(obs_render_skipped_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m])) ${local.obs_mode_gate}) ${local.obs_skip_cause}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0.1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name            = "OBS: output thread skipping frames"
    for             = "5m"
    keep_firing_for = "10m" // bursty rate metric — hold firing through dips so it doesn't flap
    condition       = "C"
    no_data_state   = "OK"
    exec_err_state  = "Error"

    annotations = {
      summary     = "OBS output thread is skipping frames (encoder lag) ${local.obs_skip_cause_note}"
      description = "Sustained output-thread skipped-frame rate > 0.1/s for 5m. The encoder can't keep up with the render thread — check the encode engine (vaapi on the shared iGPU), co-tenant encode load, and the encoder preset."
    }
    labels = {
      severity = "warning"
      service  = "obs"
      // Muted: fires continuously from routine iGPU contention on the shared
      // single-node minipc (co-tenant stage/video-pipeline load) with no
      // per-firing action to take. Kept (still evaluates + shows in the Alerting
      // UI) but routed through the always-on mute timing — see the mute=true
      // sub-route on grafana_notification_policy.root.
      mute = "true"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_platform, deployment_environment) (rate(obs_output_skipped_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m])) ${local.obs_mode_gate}) ${local.obs_skip_cause}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0.1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Highpri escalation above the render/output frame-skip warnings: fires only
  // when frame-skip has been HEAVY and SUSTAINED — i.e. the stream has been
  // visibly unwatchable for ~an hour+, not a transient burst. The two warnings
  // above use rate([5m]) + for=5m, which flaps Normal<->Pending<->Alerting every
  // few minutes: the per-clip skip pattern dips to ~0 between clips, resetting
  // the for-timer, so they never produce a single durable "the stream is bad"
  // signal (and would spam fire/resolve pairs if they did notify). This rule
  // averages the 5m render-skip rate over a rolling 1h window, so a short burst
  // can't move the hourly average — it only fires on genuinely sustained
  // degradation and cannot flap. Scoped to prod-1 (a janky stage/dev stream is
  // low-stakes and must not page). Motivating incident: the 2026-06-15 overnight
  // video-pipeline transcode starved the shared iGPU for ~10h (6-9 skipped
  // frames/s), the render warning flapped the whole time, and no durable alert
  // ever fired.
  //
  // Watches render-thread and output-thread skips together, taking whichever is
  // worse: they are the same viewer symptom (the encoder or the compositor
  // can't keep real time) and either one alone sustained for an hour is
  // unwatchable. The two are combined through a throwaway `thread` label the
  // outer max immediately drops — rate() strips __name__, so without it the two
  // families arrive as one vector holding duplicate labelsets and the query
  // errors rather than returning a maximum.
  //
  // Threshold 1/s on the 1h average — at 60fps, ~1.7% of frames dropped every
  // second for an hour, plainly visible. It is set from the data rather than
  // eyeballed: across 14 days the worst hourly average either family reached
  // was 0.24/s, so 1/s is 4x clear of the noisy baseline and still 6-9x below
  // the motivating incident. The 2/s it replaced was above anything the system
  // has ever produced short of that incident, and could not fire.
  rule {
    name           = "OBS: stream unwatchable (sustained heavy frame-skip)"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Prod stream has been dropping frames heavily for ~1h+ (unwatchable) ${local.obs_skip_cause_note}"
      description = "The 1h-average OBS skipped-frame rate on prod-1 is above 1/s on the render thread, the output thread, or both — at 60fps that is at least ~1.7% of frames gone every second for an hour, so the stream has been visibly stuttering for an extended period rather than in a transient burst. Almost always iGPU contention from a co-tenant workload (a video-pipeline transcode/calibrate job, stage VLC/OBS) or sustained host CPU pressure. Check `kubectl get pods -A | grep -E 'transcode|calibrate|pipeline'` and intel_gpu_top on the minipc; stop the offending job to restore real-time encode. The two muted early-warning rules show which thread is skipping and since when."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 4200
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_platform) (label_replace(avg_over_time(rate(obs_render_skipped_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m])[1h:1m]), \"thread\", \"render\", \"\", \"\") or label_replace(avg_over_time(rate(obs_output_skipped_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m])[1h:1m]), \"thread\", \"output\", \"\", \"\")) ${local.obs_mode_gate}) ${local.obs_skip_cause_1h}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "OBS: stream congested"
    for            = "2m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS stream output sustained congestion"
      description = "obs-websocket reports stream-output congestion > 0.5 for 2m. Upstream bandwidth or Twitch ingest is constrained."
    }
    labels = {
      severity = "warning"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 120
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform, deployment_environment) (obs_stream_output_congestion{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0.5] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Corrupt-feed detector, sourced from Loki rather than the obs_* metrics: the
  // failure it catches is upstream of OBS's own counters. When the playout
  // publish path hands OBS a stream with broken H264 reference structure, OBS
  // renders (and re-encodes) the garbage at full framerate — render/output/
  // stream skip counters all stay clean while viewers see heavy artifacts. The
  // only signal is ffmpeg's decoder complaining on the obs container's stdout,
  // hundreds of lines per minute. Motivating incident: the playout 0.17.0
  // rollout on 2026-08-19 published a corrupt stream for ~25 minutes (~12000
  // matched lines in the first 15m) and nothing paged; the healthy baseline for
  // these patterns is ~1 line per 3h, so the threshold sits orders of magnitude
  // from both sides.
  //
  // service_platform is derived from the pod name embedded in
  // service_instance_id ("prod-1.obs-twitch-<hash>.obs") so the Discord message
  // names the affected platform like the metric-sourced rules do. No mode gate:
  // a parked platform's obs pod is scaled to 0 and emits no logs at all.
  rule {
    name           = "OBS: decode errors (corrupt playout feed)"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS is logging a storm of H264 decode errors — the playout feed is corrupt"
      description = "The prod OBS container is logging sustained H264 decode errors (missing reference pictures / mmco failures) — the RTSP feed from playout has broken reference structure and viewers see heavy artifacts, while the frame-skip metrics stay clean. If this started at a playout deploy or restart, roll playout back to the previous image (`kubectl -n prod-1 set image deployment/playout-<platform> playout=ghcr.io/adanalife/playout:<prev>`); the artifacts persist through clip changes and skips, so waiting does not clear it. Compare against the other platform's obs logs to confirm it's one feed rather than both."
      link        = local.obs_decode_errors_link
    }
    labels = {
      severity = "warning"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "instant" // Grafana reflects the model's queryType back; see the data volume I/O rule
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (count_over_time({namespace=\"prod-1\", container=\"obs\"} |~ \"Missing reference picture|reference picture missing|mmco: unref|co located POCs\" | label_format service_platform=`{{ regexReplaceAll \"prod-1\\\\.obs-([a-z]+)-.*\" .service_instance_id \"$${1}\" }}` [5m]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [100] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Visibility canary, one per platform: every other stream-health rule uses
  // no_data_state=OK, so if tripbot stops emitting obs_streaming_active entirely
  // (pod crash, broken OTLP push) they all go quiet instead of firing — "lost
  // all visibility" looks identical to "healthy". absent() flips that into an
  // explicit page. no_data_state=OK is correct here: when the series IS present
  // (healthy), absent() returns nothing, which Grafana sees as no-data for ref
  // A — that's the OK case. exec_err=Alerting so a datasource error (also a
  // visibility loss) still pages.
  //
  // The obs_mode_gate keeps this honest against intentional dark: a parked OBS
  // (dark/chat-only/off) makes the series absent too, which would look identical
  // to lost visibility — the gate silences the canary unless the console says
  // this platform's OBS is meant to be up (desired replicas > 0). That's what
  // lets it page again after being parked for exactly this false-positive.
  //
  // One rule per platform because absent() can't be grouped — a single
  // absent(obs_streaming_active{prod-1}) only fires when EVERY platform is gone,
  // so a single-encoder outage (youtube blind while twitch is up) would slip
  // through. Generated from local.stream_platforms so new platforms get
  // coverage automatically.
  dynamic "rule" {
    for_each = toset(local.stream_platforms)
    content {
      name           = "OBS: ${rule.value} stream metrics absent (lost visibility)"
      for            = "5m"
      condition      = "C"
      no_data_state  = "OK"
      exec_err_state = "Alerting"

      annotations = {
        summary     = "No obs_streaming_active from prod ${rule.value} for 5m"
        description = "obs_streaming_active{deployment_environment=\"prod-1\", service_platform=\"${rule.value}\"} has been absent for 5m while the ${rule.value} OBS is meant to be up — tripbot isn't reporting stream state, so every other stream-health rule is blind for that platform. Check the prod ${rule.value} tripbot pod (crashloop? OOM?) and the OTLP push path (pkg/telemetry). This is a lost-visibility page, not a stream-state page."
      }
      labels = {
        severity = "critical"
        service  = "obs"
      }

      data {
        ref_id = "A"
        relative_time_range {
          from = 300
          to   = 0
        }
        datasource_uid = data.grafana_data_source.prometheus.uid
        model = jsonencode({
          refId         = "A"
          expr          = "absent(obs_streaming_active{service_name=\"tripbot\", deployment_environment=\"prod-1\", service_platform=\"${rule.value}\"}) ${local.obs_mode_gate}"
          instant       = true
          intervalMs    = 60000
          maxDataPoints = 43200
        })
      }
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({
          refId      = "C"
          type       = "threshold"
          expression = "A"
          conditions = [{
            type      = "query"
            evaluator = { type = "gt", params = [0] }
            operator  = { type = "and" }
            query     = { params = ["A"] }
            reducer   = { type = "last", params = [] }
          }]
        })
      }
    }
  }

  rule {
    name           = "OBS: stream reconnecting"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS stream output is reconnecting"
      description = "obs-websocket reports the {{ $labels.service_platform }} stream output has been in the reconnecting state for over 1m."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 60
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (obs_stream_output_reconnecting{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The stream-is-down page. Every other rule watches degradation or the
  // half-open divergence (silent disconnect needs obs=1/twitch=0); none catch
  // "OBS isn't broadcasting at all". A cleanly-stopped stream (OBS Stop
  // Streaming, OBS crash, a deploy gap) otherwise sails through silently —
  // found 2026-06-15 when a manual OBS stop produced zero alerts.
  // obs_streaming_active is emitted by tripbot whenever it's up (if tripbot
  // itself is down, the absent-visibility canary above covers that), so =0
  // cleanly means "not broadcasting". The obs_mode_gate limits this to
  // platforms whose OBS is meant to be up (live), so a console-parked platform
  // (dark/chat-only/off) doesn't page. for=10m so routine OBS restarts / the
  // watchdog's brief StopStream+StartStream / a rolling redeploy self-clear
  // before paging.
  rule {
    name           = "OBS: stream is down (not broadcasting)"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK" // tripbot not reporting → handled by the absent-visibility canary, not here
    exec_err_state = "Error"

    annotations = {
      summary     = "Prod OBS has not been streaming for 10m"
      description = "obs_streaming_active{deployment_environment=\"prod-1\", service_platform=\"{{ $labels.service_platform }}\"} has been 0 for 10m while the {{ $labels.service_platform }} OBS is meant to be up — it is not broadcasting (stopped, crashed, or never resumed after a restart) and viewers see nothing. Parking the platform from the console (dark/chat-only/off) disarms this; for a planned stop while it's meant to be live, add a Grafana silence. Otherwise check OBS (the obs-{{ $labels.service_platform }} pod / OBS WebSocket) and start the stream. Distinct from the silent-disconnect alert, which is OBS streaming while the platform shows offline."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (obs_streaming_active{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The #1 stream-health alert: catches the state where OBS reports
  // outputActive=true while the platform shows the channel offline. OBS's
  // built-in reconnect only fires on a drop it detects, so when the far end goes
  // away without the FIN/RST making it back, OBS keeps streaming into the void.
  // First seen in prod on 2026-05-27 ~30h into a session — manual recovery was
  // StopStream+StartStream via OBS WebSocket; tripbot's watchdog automates that
  // for twitch (3-miss debounce, 10m cooldown) and re-mints the reaped room for
  // tiktok (5-miss debounce, 30m cooldown — a re-mint costs a fresh LIVE that
  // viewers have to rejoin, so it is slower to reach for). This alert fires
  // regardless of the watchdog so we know immediately, not after the detection
  // lag + recovery sequence — and on the platforms with no watchdog it is the
  // only thing that reports the state at all.
  //
  // Per-platform, keyed on tripbot_channel_live: every tripbot stamps its series
  // with service_platform, so one rule covers every encoder and a new platform
  // arrives covered as soon as it reports liveness. The platforms that need this
  // most are the ones with no preview window — TikTok pushed into the Streamlabs
  // restream ingest for hours on 2026-07-27 with nothing reporting whether the
  // room behind it was still there.
  //
  // Expression: `by (service_platform)` on both sides keeps the subtraction
  // per-platform, so one encoder's state can't mask or fake another's. Per
  // platform: 1 = silent disconnect; 0 = aligned; -1 = harmless inverse
  // (OBS=0/platform=1, not reachable in steady state). A platform reporting no
  // liveness at all drops out of the match rather than reading as offline — the
  // lost-visibility canary above is what reports that. obs_mode_gate joins on
  // service_platform, so each platform is armed only while the console says its
  // OBS is meant to be up.
  rule {
    name           = "OBS: silent disconnect (platform sees us offline)"
    for            = "3m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Stream offline while OBS thinks it's streaming"
      description = "obs_streaming_active=1 but tripbot_channel_live=0 for 3m on {{ $labels.service_platform }} — we are streaming into the void and nobody is watching what OBS is sending. Recovery differs by platform. twitch: the RTMP socket is half-open (the platform dropped its end without OBS noticing) and tripbot's watchdog should StopStream+StartStream within ~3-4m; if it doesn't, do it by hand via OBS WebSocket (StopStream, 3s, StartStream) — see tripbot pkg/obs/watchdog. tiktok: reconnecting the push is NOT enough — a room reaped after a push gap longer than the relay target's idleTimeout is gone for good, so the room has to be re-minted; tripbot's watchdog does that through the gateway (stop then start the egress) within ~6-7m, and if it doesn't, do it by hand from the console's TikTok egress controls. youtube: check the broadcast in YouTube Studio, then restart the obs-youtube stream."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_platform) (obs_streaming_active{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) - max by (service_platform) (tripbot_channel_live{service_name=\"tripbot\", deployment_environment=\"prod-1\"})) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Notification rule paired with the silent-disconnect alert: fires when
  // the watchdog actually forced a recovery. Even a single increment is
  // meaningful — the watchdog only fires after a multi-minute debounce,
  // so any counter increase means we genuinely saw the silent-disconnect
  // state in prod. Warning (not critical) because the stream is back by
  // the time this fires; the critical alert above is the page-worthy one.
  rule {
    name           = "OBS: silent-disconnect watchdog forced a restart"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS silent-disconnect watchdog auto-recovered a stream"
      link        = local.watchdog_panel_link
      description = "tripbot_obs_silent_disconnect_restarts_total{result=\"ok\"} incremented in the last 5m — the watchdog detected OBS thinking it was streaming while the platform reported offline, and forced a recovery that worked: a StopStream+StartStream on twitch and youtube, an egress re-mint on tiktok. The stream is back up; check tripbot logs for the recovery sequence and Loki for any pattern across recurrences. A tiktok re-mint means a brand-new LIVE — viewers on the old room had to rejoin."
    }
    labels = {
      severity = "warning"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (increase(tripbot_obs_silent_disconnect_restarts_total{service_name=\"tripbot\", result=\"ok\"}[5m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The other half of the pair above, and the page-worthy one. A recovery
  // that keeps failing is a worse outage than one that fires and works, and
  // it used to be the quieter of the two: the counter only moved past the
  // error check, so through the 9h41m outage on 2026-08-05 the watchdog
  // attempted a restart every 60s, failed every time, and this metric read a
  // flat zero. Sentry was the only signal a stream-path recovery loop was
  // dead. Critical rather than warning because nothing is coming back on its
  // own — by definition the automation has already tried and lost.
  //
  // The lookback is 30m and the threshold is a second failure, not a 5m
  // window held for 10m: the watchdog's failing-restart back-off retries
  // roughly every 12 minutes, so a 5m increase() reads >0 for five minutes
  // and 0 for seven, and a `for` longer than the pulse can never be
  // satisfied. That is exactly how the 2026-08-24 YouTube egress loop went
  // unpaged — this rule flapped Normal → Pending → Normal every cycle for
  // 17 hours. A single failed attempt is still normal (OBS can be tearing
  // the output down), so the second one within 30m is the pattern.
  rule {
    name           = "OBS: silent-disconnect recovery is failing"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS silent-disconnect watchdog is restarting and not recovering"
      link        = "${local.watchdog_panel_link} · ${local.tripbot_sentry_link}"
      description = "tripbot_obs_silent_disconnect_restarts_total{result=\"failed\"} incremented twice in 30m — the watchdog is detecting the silent disconnect and its recovery is not landing, so the stream is dark right now and nothing automated is going to fix it. Restarting the OBS output is the only move this watchdog has, so a sustained failure means the fault is below it: check whether OBS itself is wedged (obs_streaming_active=1 with the output emitting no frames is the giveaway — a mechanically-successful StartStream resets the miss counter and the loop starts over), and whether anything the render pipeline depends on is hung. Bouncing the OBS pod is the escalation."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 1800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (increase(tripbot_obs_silent_disconnect_restarts_total{service_name=\"tripbot\", result=\"failed\"}[30m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }


  // The escalation tier for both watchdog rules above. Restarting the OBS
  // output is the only move the watchdog has, and a mechanically-successful
  // StartStream resets its miss counter, so a fault below the output — a
  // wedged render pipeline, a platform refusing the egress — puts it in a
  // loop where every cycle "works" and the stream never comes back. On
  // 2026-08-05 that was ~45 result="ok" recoveries in 9h41m against an OBS
  // blocked on a hung NFS mount; on 2026-08-24 it was ~85 recoveries in 17h
  // against a YouTube stream the platform had marked inactive. Neither
  // per-attempt rule reads that shape: one says "recovered", the other
  // needs the attempts to fail.
  //
  // Counted over an hour regardless of result: a real silent disconnect is
  // one restart, occasionally two. Three in an hour means recovery is being
  // needed again as fast as it fires, which is the definition of not
  // working. The remedy is categorically different from the watchdog's, so
  // the description names it — bounce the OBS pod from the console's
  // restart control, then find what the output is blocked on.
  rule {
    name           = "OBS: silent-disconnect watchdog stuck in a recovery loop"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS silent-disconnect watchdog has restarted the output 3+ times in an hour and the stream is not staying up"
      link        = "${local.watchdog_panel_link} · ${local.tripbot_sentry_link}"
      description = "tripbot_obs_silent_disconnect_restarts_total (any result) rose by 3 or more in the last hour on {{ $labels.service_platform }} — the watchdog keeps forcing a recovery and the platform keeps reporting the channel offline afterwards, so restarting the OBS output is not fixing this; after its third attempt the watchdog stands down, and the stood-down rule below carries the state from there. The fault is below the output: OBS itself wedged (obs_stream_output_total_frames flat while obs_streaming_active=1 — the encoder-wedged rule fires alongside), or the platform rejecting the stream (a 403 'Stream is inactive' from YouTube on every egress start; check Sentry). Bounce the OBS pod for that platform from the console's restart control — ~30s of hard downtime — and if the platform side is what's broken, re-arm the broadcast by hand (YouTube Studio go-live) before the next watchdog cycle."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (increase(tripbot_obs_silent_disconnect_restarts_total{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[1h]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [2] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Where the loop rule above can't follow. The watchdog stops after three
  // consecutive recoveries the channel never came back from (tripbot
  // pkg/obs/watchdog, maxRecoveryRounds) and holds
  // tripbot_obs_recovery_exhausted at 1 for as long as it is stood down. A
  // counter window can't carry that state: increase() over an hour goes quiet
  // an hour after the last restart while the stream is still dark, and
  // TikTok's 30m cooldown spreads three attempts across more than an hour, so
  // the loop rule never trips there at all. The gauge reads the state itself
  // for the whole length of the outage and clears on its own when the channel
  // comes back or the output is stopped.
  //
  // Gated like the silent-disconnect rule: parking a platform's OBS clears the
  // gauge anyway (the watchdog re-arms on an inactive output), and the gate
  // keeps a reading from a pod that died mid-stand-down from paging across a
  // park.
  rule {
    name           = "OBS: silent-disconnect watchdog stood down (recovery exhausted)"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS silent-disconnect watchdog has given up on {{ $labels.service_platform }} — the stream is dark and nothing automated will fix it"
      link        = "${local.watchdog_panel_link} · ${local.tripbot_sentry_link}"
      description = "tripbot_obs_recovery_exhausted=1 on {{ $labels.service_platform }}: the watchdog forced three recoveries in a row, the platform reported the channel offline after every one, and it has stopped restarting the output. The fault is upstream of the OBS output — the platform is not serving the stream (youtube: a broadcast YouTube marked inactive, check YouTube Studio and go live by hand; tiktok: the room is gone and the re-mint is not taking, check the gateway's egress logs; twitch: check the channel's ingest health) or OBS is pushing frames nowhere useful (the encoder-wedged rule fires alongside). Fix the platform side first. The watchdog re-arms itself once the channel reads live for three ticks; to re-arm it by hand, stop and start the OBS output or restart the tripbot pod."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (tripbot_obs_recovery_exhausted{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The case every watchdog rule above stands down for: the OBS output is
  // stopped. The watchdog only acts on an active output (an operator stopping
  // the stream is outside its scope), so obs_streaming_active=0 with
  // tripbot_channel_live=0 reads identically to "turned off on purpose" — and
  // on 2026-08-24 YouTube sat dark 90 minutes that way after a console
  // egress-stop, with nothing reporting it.
  //
  // What separates the two is the console's mode: obs_mode_gate is only armed
  // while the console says this platform's OBS is meant to be up, and parking
  // or going dark scales it down. So OBS stopped *and* channel offline while
  // the mode says live is a stream nobody meant to end. The sum is 0 only
  // when both read 0, so it can't double-page alongside the silent-disconnect
  // rule (OBS=1/platform=0 sums to 1). 15m clears the legitimate gaps — an
  // OBS bounce plus a YouTube broadcast transition is about a minute — and
  // 30 days of history at 5m resolution never reached 0 under the gate.
  rule {
    name           = "OBS: stream stopped while the console says live"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.service_platform }} has been dark for 15m with its OBS output stopped, but the console mode still says live"
      link        = local.watchdog_panel_link
      description = "obs_streaming_active=0 and tripbot_channel_live=0 on {{ $labels.service_platform }} for 15m while console_platform_component_up says its OBS is meant to be running. No watchdog covers a stopped output, so nothing will restart it. If the stop was deliberate, park the platform (or switch it to dark) from the console and this clears. Otherwise start the stream again from the console; on youtube, if the gateway refuses the egress start with `403 Stream is inactive`, the broadcast is gone — check YouTube Studio before retrying."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (service_platform) (obs_streaming_active{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) + max by (service_platform) (tripbot_channel_live{service_name=\"tripbot\", deployment_environment=\"prod-1\"})) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The wedged-encoder case: OBS reports the output active, the RTMP socket is
  // healthy, and the encoder is pushing nothing. On 2026-08-05 a hung NFS mount
  // blocked the render pipeline for 9h41m while outputActive stayed 1, so every
  // rule keyed on "is OBS streaming" read green and the silent-disconnect
  // watchdog's ~45 restarts each reconnected to ingest and then emitted zero
  // frames — mechanically successful, so they page as result="ok" rather than
  // as the failure they were.
  //
  // The discriminator is the frame counter itself: obs_stream_output_total_frames
  // climbs at the encoder's framerate whenever anything is actually going out,
  // and sits perfectly still when it isn't. max_over_time - min_over_time rather
  // than increase(): the gauge is per-stream-start, so it resets to zero on a
  // restart, and a spread reads that reset as a large positive rather than as a
  // counter rollover to extrapolate.
  //
  // Gated on obs_streaming_active = 1 so the two states this must not fire on
  // stay excluded — a stream deliberately stopped, and an OBS the poller can't
  // reach (it publishes streaming=0 and leaves the frame gauge at its last
  // value, which would otherwise look exactly like a wedge).
  //
  // Critical, and separate from the recovery-is-failing rule: the remedy differs.
  // Restarting the OBS *output* is the only move the watchdog has and it cannot
  // help here, so this one names the pod bounce.
  rule {
    name           = "OBS: encoder wedged (output active, no frames)"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "OBS says it is streaming but has sent no frames for 15m"
      description = "obs_stream_output_total_frames has not advanced in 10m while obs_streaming_active is 1 — OBS holds the output open and the encoder is producing nothing, so the stream is dark while every 'is it streaming' signal reads healthy. service_platform on the series says which platform. Restarting the OBS output will not fix this and the silent-disconnect watchdog can do nothing else: the fault is below the output, in the render pipeline or something it blocks on (a hung NFS mount did this for 9h41m on 2026-08-05). Bounce the OBS pod for that platform, then look for what the render thread was waiting on."
      link        = local.obs_frames_link
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (max_over_time(obs_stream_output_total_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[10m]) - min_over_time(obs_stream_output_total_frames{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[10m])) and on (service_platform) (max by (service_platform) (obs_streaming_active{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) == 1) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "Tripbot: disconnected from Twitch chat"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Tripbot has not been receiving Twitch chat for 5m"
      description = "tripbot_twitch_connected has been 0 for 5m — the bot is not receiving chat. Readiness does not gate on the chat connection, so the pod is healthy but silent. Chat reaches tripbot over gateway-twitch's inbound poll: compare against platform_gateway_chat_connected to localise the fault (gateway 1 / tripbot 0 puts it in the path between them), check gateway-twitch logs for failing inbound_chat requests, and verify gateway-twitch's Twitch token is still valid."
    }
    labels = {
      severity = "critical"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(tripbot_twitch_connected{service_name=\"tripbot\", deployment_environment=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Catches the failure mode the "disconnected from Twitch chat" rule above
  // can't see: chat keeps arriving (gauge = 1) but the user-access-token has
  // expired or been blanked. Twitch validates the chat token only when
  // gateway-twitch opens the IRC connection, so an expiry mid-session doesn't
  // drop it; meanwhile Helix calls 401 and the console's auth-status card
  // surfaces a "Sign in as X" link that needs a human click.
  //
  // The gauge emits 0 for "missing / blanked" — that subtraction yields
  // time(), which is huge-positive, so missing accounts fire the same alert.
  // for=1m debounces normal refresh blips.
  rule {
    name           = "Tripbot: Twitch token expired"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Tripbot's {{ $labels.account }} Twitch token is expired or missing"
      description = "tripbot_twitch_token_expires_at_seconds for the {{ $labels.account }} identity is in the past (or 0 = missing). The bot needs re-consent, which is a browser click: open the {{ $labels.account }} auth-status card in tripbot-console and follow its 'Sign in as ...' link, which lands on gateway-twitch's consent flow. gateway-twitch is the sole writer of oauth_tokens; tripbot only reads them, and picks up a new row within one tokenReloadInterval (5m) with no restart. There is no CLI bootstrap; re-consent is browser-only."
    }
    labels = {
      severity = "critical"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "time() - max by (account) (tripbot_twitch_token_expires_at_seconds{service_name=\"tripbot\", deployment_environment=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // EventSub liveness. Real-time follow / subscribe / raid delivery has no other
  // signal: the events themselves are far too sparse to alert on (a flat zero
  // for hours is the normal reading), so tripbot reports the positive instead —
  // how many subscriptions the live session is holding. On 2026-08-18 EventSub
  // was dead on prod for 7.5h with the pod Ready, tripbot_channel_live at 1 and
  // nothing firing; two Sentry issues at one event each were the only trace.
  //
  // Not mode-gated. Follows and subs arrive in every console mode, including
  // chat-only with OBS scaled to 0, so gating on the obs component would blind
  // this exactly where chat is the whole product.
  //
  // for=15m clears both self-healing cases: a socket drop redials in ~10s, and
  // a rotated broadcaster token is picked up on the next 5m token reload
  // (tripbot#1402). What survives 15m needs a human.
  rule {
    name           = "Tripbot: EventSub holds no subscriptions"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Tripbot is receiving no real-time Twitch events"
      description = "tripbot_eventsub_subscriptions{result=\"ok\"} has been 0 for 15m — no follower, subscriber, gift, resub or raid event is reaching the bot, so none of those chat shouts will fire. The loop redials every 5m on its own, so 15m of zero means redialing is not helping: the broadcaster grant is revoked or the oauth_tokens row is missing. Re-consent via the platform-gateway flow (surfaced in tripbot-console's auth card), then confirm the gauge returns to 6. Loki `eventsub` lines on tripbot-twitch carry the reason: `broadcaster token rejected` is a refused token, `skipping eventsub` means the row never loaded. Note the chat connection is independent — chat can be fine while this is dead."
    }
    labels = {
      severity = "critical"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(tripbot_eventsub_subscriptions{service_name=\"tripbot\", deployment_environment=\"prod-1\", result=\"ok\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The partial-grant sibling of the rule above, and the failure that is easier
  // to miss: a broadcaster token short one scope still subscribes to everything
  // else, so only the event types needing that scope go dead. In July 2026 that
  // killed follower announcements for eight days while the other five
  // subscriptions worked, tokenRejected never tripped, and the console's auth
  // card rendered the token healthy the whole time.
  //
  // Gated on result="ok" > 0 so a wholly refused token pages once, as the
  // critical rule above, rather than twice. Warning severity because the
  // channel is still mostly working — but the fix is the same re-consent, and
  // nothing else reports it.
  rule {
    name           = "Tripbot: EventSub subscription refused"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Twitch is refusing one of tripbot's EventSub subscriptions"
      description = "tripbot_eventsub_subscriptions{result=\"denied\"} has been above 0 for 15m while others are held — the broadcaster grant is missing a scope, so the event types needing it are silently dead and the rest keep working. A token refresh cannot fix this: it returns the original grant's scope set, so a short grant stays short through unlimited healthy rotations. Only a re-consent widens it. Which subscription failed is in Loki: `eventsub subscribe failed` on tripbot-twitch names the `event`. channel.follow v2 needs moderator:read:followers, channel.subscribe / .end / .gift / .message need channel:read:subscriptions; channel.raid needs no scope, so its failure means the token itself is bad."
    }
    labels = {
      severity = "warning"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(tripbot_eventsub_subscriptions{service_name=\"tripbot\", deployment_environment=\"prod-1\", result=\"denied\"}) and on () (max(tripbot_eventsub_subscriptions{service_name=\"tripbot\", deployment_environment=\"prod-1\", result=\"ok\"}) > 0)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Background-audio dead air — a platform's music bed is not playing. tripbot's
  // audio-fallback watchdog swaps the source onto a local bed when the radio stream drops,
  // and the local file plays immediately, so obs_background_audio_playing
  // returns to 1 within ~1m of any radio blip. Sustained 0 for 5m therefore
  // means the source is genuinely silent AND the fallback didn't restore it
  // (fallback file missing, OBS WebSocket wedged, watchdog dead) — real dead air
  // on a 24/7 stream, so critical.
  //
  // Grouped by service_platform, and that is the whole rule. Every platform runs
  // its own watchdog writing this series, so an ungrouped max() is one number
  // across all of them and only reaches 0 when every platform is silent at the
  // same moment. Prod TikTok ran silent for eight minutes on 2026-07-29 with the
  // metric collecting the whole time and this rule not firing; Dana noticed by
  // ear. Silence in Grafana during planned audio-off stretches.
  rule {
    name           = "OBS: background audio dead air (not playing)"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.service_platform }} background audio has not been playing for 5m"
      description = "obs_background_audio_playing{deployment_environment=\"prod-1\"} has been 0 for 5m on {{ $labels.service_platform }} — that platform's music bed is silent and the audio-fallback watchdog has NOT restored audio via a local bed. Viewers hear dead air. Check the obs-{{ $labels.service_platform }} pod / OBS WebSocket and the watchdog logs (audio watchdog: ...). Manual recovery: in noVNC, point the source's local file at /opt/tripbot/assets/carhum/car-hum-idle.flac, or restart that obs deploy."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (obs_background_audio_playing{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Radio unreachable a while — informational. The fallback keeps audible
  // music on air, so this isn't dead air (the dead-air rule above covers that);
  // it's a heads-up that a stream has been on a local bed instead of the
  // intended music for 20m, i.e. the radio station has been unreachable *from
  // here* for a sustained stretch. Warning → Discord, not a page. for=20m so a
  // brief radio blip the fallback rides through doesn't notify.
  //
  // Titled for what is true when it fires — radio unreachable, the stream on
  // its local bed — rather than for the fallback mechanism: "on the fallback
  // bed" reads as a fault in the fallback, when the fallback is the part working.
  //
  // Grouped by service_platform for the same reason as the dead-air rule: only
  // a platform that selected the radio bed can be on its fallback, so an
  // ungrouped max() reports "something is on the fallback" without saying what.
  rule {
    name           = "OBS: Radio unreachable, stream on its local bed for 20m"
    for            = "20m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Radio unreachable — {{ $labels.service_platform }} has been on its local bed for 20m"
      description = "obs_background_audio_on_fallback{deployment_environment=\"prod-1\"} has been 1 for 20m on {{ $labels.service_platform }} — the radio station has been unreachable, so the stream is on a local bed instead of the radio: the album when the music share has tracks, the car-hum drone when it doesn't. Read tripbot_background_audio_bed for the *selected* bed, which stays radio throughout — that is what lets the watchdog swap back. Audio is fine (not dead air); this is a heads-up. Unreachable from here is not the same as down: a probe from this network cannot tell a station outage from the station refusing this network's address, so compare against an outside vantage (Globalping, or a phone off wifi) streaming a few bytes of the configured station URL with a plain GET — curl -s <station-url> | head -c 1000 | wc -c should be >0. Down everywhere: wait for the watchdog to swap back. Up everywhere else: the block is on this network or its address, and waiting will not fix it — re-select a local bed from the console so the watchdog stops retrying."
    }
    labels = {
      severity = "warning"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (obs_background_audio_on_fallback{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Fallback album can't play — the radio is down and the stream is on the
  // car-hum drone instead of the album. The album is the radio's fallback, not
  // a selectable bed, so it is on air only during a radio outage (and at boot,
  // until the watchdog first reaches the station). When its play order is
  // empty the bed store does not go silent: it rescues the stream onto the
  // drone, which loops on its own. Audio is fine; what's broken is the
  // fallback album — no FallbackAlbums tracks on the music share, or the share
  // not mounted — and tripbot_background_audio_album_tracks is the only series
  // that says so.
  //
  // on_fallback=1 AND tracks=0 is the whole condition. tracks alone means
  // nothing off the fallback, where the play order is only built on demand.
  //
  // Every platform: any platform on the radio bed can drop onto its fallback. A
  // parked platform's tripbot keeps running, so gating per-platform on
  // console_platform_component_up keeps those instances quiet.
  //
  // for=5m: the swap to the fallback and the rescue onto the drone land on
  // separate ticks, so the wait rides out the moment between them. warning,
  // not critical — the stream is audible, on the drone rather than music.
  rule {
    name           = "OBS: fallback album can't play, stream on the car hum"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.service_platform }} is on its radio fallback with no album tracks — the car hum is on air"
      description = "obs_background_audio_on_fallback is 1 while tripbot_background_audio_album_tracks is 0 on {{ $labels.service_platform }} — the radio is unreachable and the fallback album has no tracks to play, so the bed store put the car-hum drone on air. Audio is fine (not dead air); the stream is on the drone instead of music until the radio answers. The album plays the FallbackAlbums directories off the music share, so the cause is the share: check the obs-music PVC is Bound and the tracks are on it, and look for 'no tracks for the fallback albums' in that platform's tripbot logs. Why the radio is down is the 'Radio unreachable' rule's to explain."
    }
    labels = {
      severity = "warning"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (service_platform) (obs_background_audio_on_fallback{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) == 1 and on (service_platform) (max by (service_platform) (tripbot_background_audio_album_tracks{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) == 0) ${local.obs_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# Relay health — MediaMTX is the RTSP hop between playout (publisher) and OBS
# (reader) per platform. A dead playout pipeline is otherwise indistinguishable
# from a healthy pod (rtspclientsink reports PLAYING without proving data flow,
# and a silent EOS raises no Sentry error), but every one of those black-stream
# modes — pipeline death, crash-loop, wedge-then-exit, pod gone — converges on
# the same relay-side symptom: the dashcam path loses its publisher session.
# MediaMTX flips the path's `state` label off "ready" the moment that happens,
# so the relay is the one vantage point that pages for all of them.
#
# Scope note: a publisher that stays CONNECTED but frozen (session up, no
# frames) keeps state="ready", so the no-publisher rule cannot see it. The
# playhead-freeze rule in this group covers that half, off
# playout_output_frames_total; the two together cover both ways the
# dashcam feed goes dead. The NATS rule last in the group watches the control
# plane both of their runbooks depend on to recover.
resource "grafana_rule_group" "relay_health" {
  name             = "relay-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  // One rule per platform (from local.stream_platforms, same as the obs
  // visibility canaries). state!="ready" instead of state="notReady" so the
  // rule doesn't depend on MediaMTX's exact spelling of the unhealthy state:
  // a healthy path exposes ONLY the state="ready" series, so any series
  // matching state!="ready" means the path exists and has no publisher.
  // no_data=OK keeps it quiet both when healthy (no matching series) and
  // while the relay series are still blocked by the active-series cap
  // (infra#849) — it arms itself automatically once they land.
  dynamic "rule" {
    for_each = toset(local.stream_platforms)
    content {
      name           = "MediaMTX: ${rule.value} dashcam has no publisher"
      for            = "1m"
      condition      = "C"
      no_data_state  = "OK"
      exec_err_state = "Error"

      annotations = {
        summary     = "No publisher on the ${rule.value} dashcam relay for 1m — stream is black"
        description = "MediaMTX reports the `dashcam` path on mediamtx-${rule.value} has no publisher — playout-${rule.value} stopped publishing (pipeline error, crash-loop, wedge-then-exit, or pod down), and the ${rule.value} OBS Dashcam source is showing a frozen frame or black. Check `kubectl -n prod-1 get pods | grep playout-${rule.value}` and its logs. A crash-loop that keeps dying on the same clip is the resume-from-lastplayed corrupt-clip trap — send `!skip` over NATS to advance past the wedged clip. Parking the platform below dark from the console (which scales mediamtx-${rule.value} to 0) disarms this automatically; no manual silence needed."
      }
      labels = {
        severity = "critical"
        service  = "playout"
      }

      data {
        ref_id = "A"
        relative_time_range {
          from = 300
          to   = 0
        }
        datasource_uid = data.grafana_data_source.prometheus.uid
        model = jsonencode({
          refId         = "A"
          expr          = "max(paths{name=\"dashcam\", state!=\"ready\", pod=~\"mediamtx-${rule.value}.*\"}) and on () (console_platform_component_up{component=\"mediamtx\", service_platform=\"${rule.value}\", deployment_environment=\"prod-1\"} > 0)"
          instant       = true
          intervalMs    = 60000
          maxDataPoints = 43200
        })
      }
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({
          refId      = "C"
          type       = "threshold"
          expression = "A"
          conditions = [{
            type      = "query"
            evaluator = { type = "gt", params = [0] }
            operator  = { type = "and" }
            query     = { params = ["A"] }
            reducer   = { type = "last", params = [] }
          }]
        })
      }
    }
  }

  // Visibility canary, one per platform: the no-publisher rule above is
  // no_data=OK, so if the relay's series vanish entirely (mediamtx pod down —
  // which also blacks the stream — or the scrape/ingest path dead) it goes
  // quiet instead of firing. absent() flips that into an explicit page, same
  // pattern as the vlc stream-metrics canaries.
  dynamic "rule" {
    for_each = toset(local.stream_platforms)
    content {
      name           = "MediaMTX: ${rule.value} relay metrics absent (lost visibility)"
      for            = "5m"
      condition      = "C"
      no_data_state  = "OK"
      exec_err_state = "Alerting"

      annotations = {
        summary     = "No metrics from the ${rule.value} MediaMTX relay for 5m"
        description = "paths{name=\"dashcam\", pod=~\"mediamtx-${rule.value}.*\"} has been absent for 5m — either the mediamtx-${rule.value} pod is down (the ${rule.value} OBS loses its Dashcam feed: black stream) or the scrape/ingest path is broken (the no-publisher page above is blind either way). Check `kubectl -n prod-1 get pods | grep mediamtx-${rule.value}`, then the alloy-metrics logs for err-mimir-max-active-series rejections (the free-tier active-series cap)."
      }
      labels = {
        severity = "critical"
        service  = "playout"
      }

      data {
        ref_id = "A"
        relative_time_range {
          from = 300
          to   = 0
        }
        datasource_uid = data.grafana_data_source.prometheus.uid
        model = jsonencode({
          refId         = "A"
          expr          = "absent(paths{name=\"dashcam\", pod=~\"mediamtx-${rule.value}.*\"}) and on () (console_platform_component_up{component=\"mediamtx\", service_platform=\"${rule.value}\", deployment_environment=\"prod-1\"} > 0)"
          instant       = true
          intervalMs    = 60000
          maxDataPoints = 43200
        })
      }
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({
          refId      = "C"
          type       = "threshold"
          expression = "A"
          conditions = [{
            type      = "query"
            evaluator = { type = "gt", params = [0] }
            operator  = { type = "and" }
            query     = { params = ["A"] }
            reducer   = { type = "last", params = [] }
          }]
        })
      }
    }
  }

  // The publish hop's quality half. The two rules above catch a publisher that
  // is gone or frozen; this one catches a publisher that is connected and
  // progressing while the relay is not receiving everything it sends. MediaMTX
  // discards any frame a lost RTP packet landed in, so readers decode against
  // broken references and viewers see artifacts until the next keyframe, and
  // every other vantage point reads healthy: the playhead advances, the path
  // stays ready, playout's own frame-gap counter sits at ~1 per 6h, and OBS's
  // render/output/stream skip counters stay clean. The decode-error rule in
  // stream-health is the only other signal and it is calibrated for a corrupt
  // feed (>100 matched lines per 5m); a chronic 0.2% loss produces ~1.
  //
  // Zero is the baseline this asserts. The hop is pod-to-pod on one node over
  // RTSP-interleaved TCP, which cannot drop packets. Two measurements attest
  // the read hop: rtsp_sessions_outbound_rtp_packets_reported_lost{state="read"}
  // sits at 0 against the 17.9M and 40.3M packets the relays had sent
  // (2026-08-21), and obs's own "RTP: missed" evidence — the signal obs#106 was
  // judged on — is clean. The publish side joined the TCP transport in
  // playout#139. A nonzero rate means something put the transport back on UDP:
  // a playout image predating that fix, or a sink rebuilt without
  // protocols=tcp.
  //
  // 100 per 15m rather than >0 so a session teardown mid-window can't page.
  // The regime a viewer reported on 2026-08-20 ran ~1400 per 15m (0.22% of
  // packets, artifacts every ~18s), and the UDP era's worst 6h held 92000, so
  // the threshold sits an order of magnitude under what is visible on stream
  // and two above what a clean session produces.
  dynamic "rule" {
    for_each = toset(local.stream_platforms)
    content {
      name           = "MediaMTX: ${rule.value} publisher is losing RTP packets"
      for            = "15m"
      condition      = "C"
      no_data_state  = "OK" // no publish session → the no-publisher rule pages, not this
      exec_err_state = "Error"

      annotations = {
        summary     = "The ${rule.value} relay is losing RTP packets from playout — viewers see artifacts"
        description = "mediamtx-${rule.value} has been counting lost RTP packets on its publish session for 15m: playout-${rule.value}'s stream is arriving with gaps, MediaMTX discards every frame a gap lands in, and the ${rule.value} feed shows decoding artifacts until each next keyframe. Nothing else reports it — the playhead advances, the path stays ready, and OBS's frame-skip counters stay clean. Confirm the loss is on the publish leg with `kubectl -n prod-1 logs deploy/mediamtx-${rule.value} | grep 'RTP packet is missing'`, then check the transport: `kubectl -n prod-1 get deploy playout-${rule.value} -o jsonpath='{.spec.template.spec.containers[0].image}'` must be an image carrying the TCP publish (playout#139). Loss on an image that has it means the RTSP session negotiated UDP anyway — read the relay's session log line, which names the transport."
      }
      labels = {
        severity = "warning"
        service  = "playout"
      }

      data {
        ref_id = "A"
        relative_time_range {
          from = 900
          to   = 0
        }
        datasource_uid = data.grafana_data_source.prometheus.uid
        model = jsonencode({
          refId         = "A"
          expr          = "sum(increase(rtsp_sessions_inbound_rtp_packets_lost{state=\"publish\", path=\"dashcam\", pod=~\"mediamtx-${rule.value}.*\"}[15m])) and on () (console_platform_component_up{component=\"mediamtx\", service_platform=\"${rule.value}\", deployment_environment=\"prod-1\"} > 0)"
          instant       = true
          intervalMs    = 60000
          maxDataPoints = 43200
        })
      }
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({
          refId      = "C"
          type       = "threshold"
          expression = "A"
          conditions = [{
            type      = "query"
            evaluator = { type = "gt", params = [100] }
            operator  = { type = "and" }
            query     = { params = ["A"] }
            reducer   = { type = "last", params = [] }
          }]
        })
      }
    }
  }

  // The frozen-publisher half of the no-publisher page above. When the pipeline
  // wedges without tearing down the RTSP session, MediaMTX keeps the path
  // state="ready" and the reader keeps pulling — the last frame just never
  // changes, so a black/frozen stream reads as healthy from every other
  // vantage point. playout_output_frames_total is the one signal that proves
  // media is moving: a pad probe on the pipeline's output tee counts every
  // frame, so its rate is the output fps (60 healthy) and goes to 0 the moment
  // the streaming thread stops. playout_pipeline_running_time_ms cannot stand
  // in for it — that gauge is pipeline clock minus base time, and advances
  // 1000ms per second through a wedge.
  //
  // rate() on a counter, so a restart or a redeploy reads as a reset rather
  // than a drop, and a pod with too little history to compute a rate drops out
  // of the result.
  //
  // Threshold with margin instead of == 0: 2 fps is 3% of realtime, far below
  // even a badly-degraded-but-progressing pipeline, and absorbs a stray frame
  // or sampling jitter at the window edges.
  //
  // Per service_platform via `by`, so one platform's wedge can't be masked by
  // another holding realtime, and a new platform arrives covered. no_data=OK:
  // a parked or crashed playout stops reporting entirely, which is the
  // no-publisher rule's page, not this one. The counter's series first appears
  // with its first frame, so a pipeline that has never emitted one since boot
  // is no data here too.
  rule {
    name           = "Playout: playhead frozen (stream is a still frame)"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK" // playout not reporting → the no-publisher rule pages, not this
    exec_err_state = "Error"

    annotations = {
      summary     = "Playout playhead frozen for 5m — the dashcam feed is a still frame"
      description = "playout-{{ $labels.service_platform }} put out fewer than 2 frames per second (`rate(playout_output_frames_total[5m])`, 60 when healthy) while the {{ $labels.service_platform }} relay is meant to be up — the GStreamer pipeline is wedged but still holding its RTSP session, so MediaMTX reports the `dashcam` path healthy and the no-publisher page stays quiet while viewers see a frozen frame. Check `kubectl -n prod-1 logs playout-{{ $labels.service_platform }}` for a stalled decode or a silent EOS, then restart the pod from the console; a pipeline that re-wedges on the same clip is the corrupt-clip trap — send `!skip` over NATS to advance past it. Parking the platform below dark from the console (which scales mediamtx-{{ $labels.service_platform }} to 0) disarms this automatically."
    }
    labels = {
      severity = "critical"
      service  = "playout"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (rate(playout_output_frames_total{service_name=\"playout\", deployment_environment=\"prod-1\"}[5m])) ${local.relay_mode_gate}"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [2] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The control plane behind the two rules above. Both of their runbooks end in
  // "send `!skip` over NATS", so a dead NATS link makes them unactionable at the
  // moment they fire: playout keeps looping the corpus while every playback
  // command (find/goto/timewarp/skip) is dropped silently, with no Sentry error
  // and no relay-side symptom. playout_nats_connected is 1 while the connection
  // is up and 0 while it's down, including before the first successful connect —
  // the boot race where playout comes up ahead of NATS.
  //
  // Ungated, unlike the playhead rules: NATS matters whenever playout runs, and
  // chat-map mode runs playout with mediamtx parked, so local.relay_mode_gate
  // would disarm the rule in a mode where dropped commands still matter. The
  // gauge is only emitted while playout is running, so series presence is the
  // gate — no_data=OK covers a parked or crashed playout, which the no-publisher
  // rule pages for instead.
  //
  // Per service_platform via `by`, with min so a platform reporting 0 can't be
  // masked by a sibling holding its connection.
  //
  // for=10m rides out a NATS pod restart and the boot race, both of which show
  // a legitimate 0 for a few sampling intervals (the gauge is sampled every 5s).
  // Commands being dropped degrades control without blacking the stream, so
  // severity is warning — Discord only, no ntfy escalation.
  rule {
    name           = "Playout: NATS control plane disconnected"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK" // playout not running → the no-publisher rule pages, not this
    exec_err_state = "Error"

    annotations = {
      summary     = "Playout on {{ $labels.service_platform }} has been off NATS for 10m — playback commands are being dropped"
      description = "playout_nats_connected has been 0 for 10m on playout-{{ $labels.service_platform }} — the pipeline keeps looping the corpus, but every playback command (`!skip`, find/goto/timewarp) is silently dropped, so the playhead-freeze and no-publisher runbooks can't be carried out. Check the NATS pod (`kubectl -n prod-1 get pods | grep nats`) first, then `kubectl -n prod-1 logs playout-{{ $labels.service_platform }}` for reconnect attempts; playout does not re-resolve NATS on its own if it came up before the server was reachable, so restarting the playout pod clears that case."
    }
    labels = {
      severity = "warning"
      service  = "playout"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min by (service_platform) (playout_nats_connected{service_name=\"playout\", deployment_environment=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# Gate health — the stream-health rules AND their queries with
# console_platform_component_up (the console's per-platform run-state) so a
# parked platform doesn't page. If that metric disappears — console down, its
# scrape/ingest path broken — the gate goes empty and every gated rule silently
# stops firing: exactly the blind spot we're trying to avoid. absent() turns
# that into a loud page instead.
#
# One rule per gated component, from local.gated_components. absent() can't be
# grouped, so a single canary over both components only fires when the console
# stops emitting entirely — the console emitting obs while dropping mediamtx
# would un-arm both playout playhead-freeze rules with nothing to say so. The
# two components come from one emitter, which is what makes that case unlikely
# and also what would make it invisible. Critical → ntfy.
resource "grafana_rule_group" "gate_health" {
  name             = "gate-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  dynamic "rule" {
    for_each = toset(local.gated_components)
    content {
      name           = "Stream gate metric absent (${rule.value} mode gating blind)"
      for            = "10m"
      condition      = "C"
      no_data_state  = "OK"
      exec_err_state = "Alerting"

      annotations = {
        summary     = "console_platform_component_up{component=\"${rule.value}\"} has been absent for 10m — the rules gated on it can't tell parked from broken"
        description = "console_platform_component_up{component=\"${rule.value}\", deployment_environment=\"prod-1\"} has been absent for 10m. The stream-health rules gate on this metric to follow platform mode, so while it's gone every rule gated on this component evaluates its gate as empty and silently stops firing — a real outage could go unpaged. obs gates the OBS-side rules; mediamtx gates the playout playhead-freeze rules. Check the tripbot-console pod (`kubectl -n prod-1 get pods | grep tripbot-console`), its /metrics endpoint, and the alloy-metrics scrape/ingest path. no_data is OK because a present series makes absent() return nothing."
      }
      labels = {
        severity = "critical"
        service  = "monitoring"
      }

      data {
        ref_id = "A"
        relative_time_range {
          from = 600
          to   = 0
        }
        datasource_uid = data.grafana_data_source.prometheus.uid
        model = jsonencode({
          refId         = "A"
          expr          = "absent(console_platform_component_up{component=\"${rule.value}\", deployment_environment=\"prod-1\"})"
          instant       = true
          intervalMs    = 60000
          maxDataPoints = 43200
        })
      }
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({
          refId      = "C"
          type       = "threshold"
          expression = "A"
          conditions = [{
            type      = "query"
            evaluator = { type = "gt", params = [0] }
            operator  = { type = "and" }
            query     = { params = ["A"] }
            reducer   = { type = "last", params = [] }
          }]
        })
      }
    }
  }
}

# Gateway health — the per-platform API gateway sits on tripbot's critical path
# (every Helix / Data-API call routes through it). Three complementary
# prod-scoped liveness signals, all critical: the consumer-side reachability
# gauge tripbot emits, split per platform (catches "one bot instance can't reach
# its gateway"), an absent() canary on the gateway's own scraped liveness gauge
# (catches "the gateway process is gone"), and the inbound-chat poll rate
# (catches "the gateway is alive and has stopped listening").
#
# The warnings watch things the gateway can get wrong while perfectly alive:
# withholding errors from Sentry once its hourly cap is hit,
# and holding metadata that disagrees with what the operator saved. Both are
# quiet failures — the first looks like a healthy silence, the second like a
# successful save.
#
# The gateway-side rules scope to prod with namespace, the label the annotation
# scrape attaches — the gateway's metrics arrive that way, not over OTLP. The
# consumer-side reachability rule is the exception: tripbot ships over OTLP, so
# it scopes with deployment_environment and splits on service_platform. The scrape
# is fresh enough to alert on: measured across the six prod gateways,
# time() - timestamp(platform_gateway_up) sits at 14-54s. The 20min-1h
# staleness worth avoiding belongs to KSM series, not to allowlisted pod
# scrapes, so check time() - timestamp(<metric>) before ruling a scraped
# family out rather than assuming either way.
#
# Note the scrape reaches Grafana Cloud only because the cloud destination's
# metricProcessingRules keep-regex in k8s/monitoring/prod-1/values.yml names
# platform_gateway_* — that allowlist is load-bearing for these rules. Renaming
# the family or narrowing the regex silently drops them, and with
# no_data_state OK a dropped family reads as "nothing wrong".
resource "grafana_rule_group" "gateway_health" {
  name             = "gateway-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Gateway: unreachable from tripbot"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "tripbot-{{ $labels.service_platform }} can't reach its platform-gateway"
      description = "tripbot_gateway_up has been 0 for 5m on prod-1's {{ $labels.service_platform }} instance — that instance's gateway calls are failing at the transport layer (connection refused, timeout, DNS), so its Helix/Data-API-backed features (live status, audience, chat send) are degraded. Check the gateway pod for that platform (crashloop? OOM? all replicas down?), the in-namespace Service, and any NetworkPolicy. One platform alerting alone points at that pair; every platform alerting at once points at something shared. Distinct from the gateway-side absent canary, which fires when the gateway stops reporting entirely."
    }
    labels = {
      severity = "critical"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min by (service_platform) (tripbot_gateway_up{service_name=\"tripbot\", deployment_environment=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "Gateway: prod metrics absent (lost visibility)"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "No platform_gateway_up from prod-1 for 5m"
      description = "platform_gateway_up{namespace=\"prod-1\"} has been absent for 5m — the gateway genuinely isn't reporting (all replicas down, or the scrape/ingest path is broken). Check `kubectl get pods -n prod-1 | grep gateway`, then the alloy-metrics logs for err-mimir-max-active-series rejections (the free-tier active-series cap). no_data is OK because a present series makes absent() return nothing."
    }
    labels = {
      severity = "critical"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "absent(platform_gateway_up{namespace=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
  rule {
    name           = "Gateway: Sentry throttle is dropping errors"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "A prod gateway hit its hourly Sentry cap — errors are being thrown away"
      description = "platform_gateway_sentry_events_dropped_total{reason=\"hourly_cap\"} rose on {{ $labels.job }} ({{ $labels.pod }}) — that gateway threw errors away instead of reporting them, so Sentry has gone quiet for a reason that looks exactly like healthy. Read the pod's logs for the window rather than trusting Sentry's issue list, which is missing whatever the cap swallowed. A cap hit almost always means one error repeating fast: find that one and fix it rather than raising the cap. The cooldown label is the ordinary case and deliberately not alerted on — it only says a repeat was withheld inside the fingerprint window. no_data is OK because the counter is absent until a platform-gateway release carries it to prod (prod runs the pinned image, not main)."
    }
    labels = {
      severity = "warning"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (job, pod) (increase(platform_gateway_sentry_events_dropped_total{reason=\"hourly_cap\", namespace=\"prod-1\"}[15m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
  rule {
    name           = "Gateway: platform disagrees with saved metadata"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.platform }} is holding a different {{ $labels.field }} than the one we saved"
      description = "platform_gateway_metadata_drift has been 1 for 15m on {{ $labels.platform }}/{{ $labels.field }} — the platform is holding something other than the operator's saved value, so an edit that the console reported as saved did not take. The store is write-side only: it records what was last sent, which stops being true when the platform rejects the write. Most likely a missing scope on the write path (the pending Twitch re-consent makes title edits 401 with channel:manage:broadcast absent) or a value truncated upstream past a limit the field declaration does not know about. Check the platform's card in the console — it shows stored beside live — then the gateway pod's logs for the failed write. A value changed in the platform's own UI drifts the same way and is benign; re-save from the console to converge. no_data is OK: an unreachable platform records nothing rather than claiming agreement, and the gauge is absent until a platform-gateway release carries it to prod (prod runs the pinned image, not main)."
    }
    labels = {
      severity = "warning"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (platform, field) (platform_gateway_metadata_drift{namespace=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The gauge that was right when everything else was wrong. Through the 15.5h
  // chat outage of 2026-08-30 this read 0 on gateway-twitch the whole time,
  // while tripbot_twitch_connected sat green on a flag that only meant "RunChat
  // is running" — and nothing was watching it. This is that watch.
  //
  // Scoped to gateway-twitch by job, and it has to be: the gauge carries no
  // platform label, and gateway-youtube correctly reads 0 every night the
  // channel is off-air, because YouTube chat exists only during a broadcast.
  // An unscoped rule here would page nightly on a healthy system.
  //
  // Pairs with "Tripbot: disconnected from Twitch chat" rather than duplicating
  // it: this one is the gateway's own view of its IRC connection, that one is
  // tripbot's view of its poll of the gateway. Gateway 0 is the IRC leg or the
  // tripbot4000 token; gateway 1 with tripbot 0 is the hop between them.
  //
  // no_data is OK: an absent series means the gateway isn't reporting at all,
  // which is what "No platform_gateway_up from prod-1" above is for.
  rule {
    name           = "Gateway: gateway-twitch is not connected to Twitch chat"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "gateway-twitch has not been connected to Twitch chat for 5m"
      description = "platform_gateway_chat_connected{job=\"gateway-twitch\"} has been 0 for 5m — the gateway is not holding an IRC connection to the channel, so no chat reaches tripbot and no command can run. Twitch chat is reachable off-stream, so unlike YouTube this is never explained by the channel being off-air. Check the pod (`kubectl -n prod-1 logs deploy/gateway-twitch | grep -i chat`), then the tripbot4000 credential: the oauth_tokens row for (twitch, tripbot4000) must exist with expires_at in the future, and re-consent is a browser click from the console's auth-status card. Compare against tripbot_twitch_connected to localise: both 0 is this gateway leg, gateway 1 with tripbot 0 is the hop between them."
    }
    labels = {
      severity = "critical"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max(platform_gateway_chat_connected{job=\"gateway-twitch\", namespace=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // A read-only platform that never polls is chat-dead in a way nothing else
  // notices: the pod is up, platform_gateway_up reads 1, the console's card is
  // green, and no message ever arrives. Prod tiktok shipped exactly that once,
  // on a missing <PLATFORM>_API_URL, and the only witness was someone asking
  // why the bot had stopped answering.
  //
  // Keyed off the poll itself rather than off inbound message volume, which is
  // legitimately zero for hours on a slow-tv stream. The poll is not: measured
  // over 7 days, gateway-twitch's inbound_chat rate sits flat at 0.1/s and
  // never dips, off-stream nights included, so anything at zero is a defect.
  //
  // No job filter, deliberately: the series exists only for a gateway that
  // polls, so gateway-youtube — whose inbound poll is off behind the Data API
  // quota question — contributes nothing rather than needing an exclusion that
  // would have to be removed by hand the day inbound is turned on.
  //
  // no_data is OK for the same reason: a gateway that has stopped reporting at
  // all is "No platform_gateway_up from prod-1" above, not this.
  rule {
    name           = "Gateway: inbound chat poll has stopped"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.job }} has not polled for inbound chat in 10m"
      description = "platform_gateway_requests_total{op=\"inbound_chat\"} has been flat for 10m on {{ $labels.job }} — the gateway is alive and answering, but it has stopped asking the platform for messages, so chat is silently one-way: tripbot can still send, and nothing a viewer types will ever reach a command handler. The usual cause is configuration rather than a crash — a missing or wrong <PLATFORM>_API_URL leaves the poll loop with nowhere to go. Check the pod's env and its logs for the poll loop exiting (`kubectl -n prod-1 logs deploy/{{ $labels.job }}`). Sending still works, so the console and the platform both look healthy from outside."
    }
    labels = {
      severity = "critical"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (job) (rate(platform_gateway_requests_total{namespace=\"prod-1\", op=\"inbound_chat\"}[10m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [0.001] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
  rule {
    name           = "Gateway: YouTube Data API is refusing calls (quota)"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Prod YouTube API calls are getting 403s, most likely the daily quota is spent"
      description = "platform_gateway_upstream_errors_total{provider=\"youtube\", status=\"403\"} has been rising for 5m in prod-1. Almost always this is the Data API daily quota (110k units, resets at midnight Pacific = 08:00Z): until the reset YouTube chat goes unread, and broadcast/egress/metadata reads fail. Confirm with `quotaExceeded` in the gateway-youtube logs; any other 403 reason (forbidden, insufficientPermissions) is a credential or scope problem instead. The usual cause is the live-chat poll cadence — YOUTUBE_POLL_FLOOR_MS / YOUTUBE_POLL_CEILING_MS in platform-gateway's cdk8s/config.py; a liveChatMessages poll costs ~5 units, so a flat 2s poll spends 110k in ~12h. The GCP console's Quotas page for the YouTube Data API shows the day's usage. no_data is OK: the counter has no 403 series until the first one."
    }
    labels = {
      severity = "warning"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum(increase(platform_gateway_upstream_errors_total{provider=\"youtube\", status=\"403\", namespace=\"prod-1\"}[15m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [5] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
  rule {
    name           = "Gateway: token store unreachable, serving remembered credentials"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "A prod gateway cannot reach Postgres and is answering from the credentials it last read"
      description = "platform_gateway_token_store_reachable has been 0 for 10m on {{ $labels.job }} — its readiness probe's ping of the token store is failing. The pod stays Ready and keeps serving on purpose: chat send and reads go on from the tokens held in memory. What has stopped is everything that writes — token refreshes and consents — so the clock is the access token's lifetime (about four hours for Twitch, one for YouTube), after which that platform's calls start answering 401. Check the Postgres cluster first (pg-rw in prod-1-data); if it is healthy, look at the gateway's own path to it (DNS, NetworkPolicy, the pool's connection errors in the pod log). A gateway restarted while the store is down comes up with nothing remembered. no_data is OK: an instance on the offline adapter has no store to ping."
    }
    labels = {
      severity = "warning"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min by (job) (platform_gateway_token_store_reachable{namespace=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
  rule {
    name           = "Gateway: inbound chat dropped unread"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "A prod gateway trimmed chat from its buffer before tripbot read it"
      description = "platform_gateway_chat_unread_dropped_total rose on {{ $labels.job }} ({{ $labels.platform }}) — the gateway's inbound buffer filled and its oldest messages were discarded before the consumer's cursor reached them, so those chat lines and any commands in them never reached tripbot. The buffer only fills when the consumer stops polling or falls far behind: check that platform's tripbot pod (restarting? blocked?) and tripbot_gateway_up, then the gateway's request rate for op=inbound_chat. The expression subtracts the value 15m ago and treats a missing one as zero, because the series does not exist until the first drop and increase() reads a newborn counter as no change. no_data is OK for the same reason: a gateway that has dropped nothing exports no series."
    }
    labels = {
      severity = "warning"
      service  = "gateway"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (job, platform) (platform_gateway_chat_unread_dropped_total{namespace=\"prod-1\"} - (platform_gateway_chat_unread_dropped_total{namespace=\"prod-1\"} offset 15m or platform_gateway_chat_unread_dropped_total{namespace=\"prod-1\"} * 0))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Batch health — the scheduled work that keeps a *future* promise, where the
// symptom of failure arrives days after the cause and looks like nothing at all.
//
// The population: guessr's round-generation CronJob, the hourly prod Postgres
// dump, and video-pipeline's long batch passes (last rule). guessr's runs
// weekly and keeps the game's schedule topped up; the game goes dark the day
// after its last scheduled date, and nothing about that is loud. A run that
// happens is watched from inside it (verify_days.sh fails it on any upcoming
// date short of a full game) and from outside it (the schedule-depth rule
// below reads the horizon from D1) — but neither can fire for a run that never
// happened, which is the failure mode with no other witness.
//
// So the signal is neither "did a job fail" nor "did a job run" but "how long
// since one *succeeded*", which collapses both into one number and needs no
// job-level series at all. See the marker-label exception in
// k8s/monitoring/prod-1/values.yml for how a stage-1 series reaches the cloud
// at all — this alert is the only reason it does.
resource "grafana_rule_group" "batch_health" {
  name             = "batch-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name      = "guessr: round generation has not succeeded in 8 days"
    for       = "1h"
    condition = "C"
    // Alerting, not OK, and deliberately: both series vanishing is the silent
    // blindness this rule exists to prevent — the CronJob deleted, KSM broken,
    // or the values.yml marker exception regressed so the series stops reaching
    // the cloud. It also makes a wrong label selector here fail loudly on the
    // first evaluation instead of never firing, which is the failure mode an
    // alert nobody has seen fire cannot be distinguished from.
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "guessr-rounds last succeeded over 8 days ago — the schedule is not being topped up"
      description = "The weekly guessr-rounds CronJob in stage-1 has not recorded a success in 8 days, so the game's schedule is running down with nothing refilling it. At the weekly cadence and a 14-day horizon this leaves roughly six days before a date has no rounds on it, which is a player-visible dark day. Read the last run with `kubectl -n stage-1 get jobs -l app.kubernetes.io/name=guessr-rounds` and its pod logs; `task schedule:prod` and `task schedule:stage` in the guessr repo say how much runway is actually left. A run that failed verify_days.sh logs `has dates scheduled with fewer than 5 rounds` and lists them. To generate outside the schedule: `kubectl -n stage-1 create job --from=cronjob/guessr-rounds guessr-rounds-manual`. If this fires with no CronJob in the cluster at all, the alert is telling you the object is gone rather than the run is late — check Argo."
    }
    labels = {
      severity = "warning"
      service  = "guessr"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // `or` on kube_cronjob_created is the floor for a CronJob that has never
        // succeeded: the two metrics carry different __name__ so neither drops
        // the other, and max() then takes the later of "when it last worked" and
        // "when it first existed". Without the fallback a never-run CronJob
        // reads as no-data, which is indistinguishable from a broken pipeline.
        expr          = "time() - max(kube_cronjob_status_last_successful_time{namespace=\"stage-1\", cronjob=\"guessr-rounds\"} or kube_cronjob_created{namespace=\"stage-1\", cronjob=\"guessr-rounds\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        // 691200s is 8 days: one missed weekly run plus a day of slack, so a
        // single late or retried run is not a page. Two missed runs is 15 days,
        // past the horizon — this has to fire before that.
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [691200] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name      = "guessr: the prod schedule runs out within 6 days"
    for       = "6h"
    condition = "C"
    // The rule above watches the generator; this one watches what it is for.
    // A run can succeed and still leave the horizon thin — a drained queue, a
    // pool with nothing left to draw — and that is invisible to success age.
    // Alerting on no data because the query COALESCEs an empty schedule to -1:
    // a missing row means the datasource stopped answering, not that all is well.
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "guessr prod has fewer than 6 days of rounds scheduled"
      description = "The last date in prod's round_days is under 6 days away, so the game goes dark the day after it unless the schedule is topped up. The weekly guessr-rounds run keeps 14 days ahead, so the trough is 7: below 6 means a run failed to fill, not just that one is due. Read the horizon with `task schedule:prod` in the guessr repo (days_left, the queued pool, unplaced rounds), and the last run's logs with `kubectl -n stage-1 get jobs -l app.kubernetes.io/name=guessr-rounds`. A run that succeeded with nothing queued to draw from is the usual cause. To generate now: `kubectl -n stage-1 create job --from=cronjob/guessr-rounds guessr-rounds-manual`. A value of -1 is an empty round_days table."
    }
    labels = {
      severity = "warning"
      service  = "guessr"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = grafana_data_source.guessr_d1.uid
      // The same Infinity shape as the guessr dashboard's panels (see
      // grafana-guessr.tf); the backend parser is what makes it evaluable
      // server-side. The SQL is guessr's own schedule.sql horizon read.
      model = jsonencode({
        refId  = "A"
        type   = "json"
        source = "url"
        format = "table"
        parser = "backend"
        url    = "/${local.guessr_d1_production}/query"
        url_options = {
          method            = "POST"
          body_type         = "raw"
          body_content_type = "application/json"
          data              = jsonencode({ sql = "SELECT COALESCE(CAST(julianday(MAX(date)) - julianday(date('now')) AS INTEGER), -1) AS days_left FROM round_days" })
        }
        root_selector = "result.0.results"
        columns       = [{ selector = "days_left", text = "days_left", type = "number" }]
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        // 14-day horizon topped up weekly: 7 at the trough, so 6 is one day of
        // slack past a run that should have filled it.
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [6] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name      = "guessr: no daily smoke game played yesterday or today"
    for       = "1h"
    condition = "C"
    // The two rules above watch whether there will be a game; this one watches
    // whether today's can be played. guessr's prod-smoke workflow runs smoke.sh
    // against guessr.dana.lol once a day and, as its last step, plays the
    // day's five rounds as a real player — so a game on record is a run in
    // which every check passed.
    //
    // Counted in UTC calendar days, not hours, because the play is keyed by
    // date and GitHub's cron is no clock: the 07:37 schedule starts anywhere
    // from 8 to 17 hours late and skips some days outright. Two late runs can
    // land on one UTC date, and the second writes nothing new (the first play
    // wins), so an hours-since-last-play reading crosses a day without any run
    // having failed. Neither yesterday's nor today's game on record is the
    // first reading that means a run failed or none happened; Discord hears
    // about a failed run at once, from the workflow itself.
    //
    // Found by its pin and not its player id: the id is the game's only
    // credential and stays in the repo's Actions secrets, while smoke.sh always
    // guesses exactly 40, -100, a point no hand lands on.
    //
    // Bounded to the last few game dates so it seeks plays_by_date_points: this
    // runs every minute, D1's free tier allows 5M rows read a day across the
    // account, and past that the game itself stops answering.
    //
    // Alerting on no data because the query COALESCEs "none in that window" to
    // 9999: a missing row means the datasource stopped answering.
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "guessr prod has not passed its daily smoke game yesterday or today"
      description = "The prod-smoke workflow in the guessr repo plays today's game on guessr.dana.lol once a day and records it only when every check before it passed. Neither yesterday's nor today's game (UTC) is on record, so either the last run failed — the live game may not be playable — or the workflow did not run. Read the latest run with `gh run list --repo adanalife/guessr --workflow prod-smoke.yml --limit 3`, then `gh run view <id> --log-failed`; its log names the assertion that failed. To reproduce the read-only half from a laptop: `task smoke -- https://guessr.dana.lol` in the guessr repo. Re-run with `gh workflow run prod-smoke.yml --repo adanalife/guessr` once fixed. A value of 9999 days means no smoke game is on record for the last 3 days' games."
    }
    labels = {
      severity = "warning"
      service  = "guessr"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = grafana_data_source.guessr_d1.uid
      // The same Infinity shape as the schedule rule above.
      model = jsonencode({
        refId  = "A"
        type   = "json"
        source = "url"
        format = "table"
        parser = "backend"
        url    = "/${local.guessr_d1_production}/query"
        url_options = {
          method            = "POST"
          body_type         = "raw"
          body_content_type = "application/json"
          data              = jsonencode({ sql = "SELECT COALESCE(CAST(julianday(date('now')) - julianday(date(MAX(played_at))) AS INTEGER), 9999) AS days FROM plays WHERE date >= date('now', '-3 days') AND guess_lat = 40 AND guess_lng = -100" })
        }
        root_selector = "result.0.results"
        columns       = [{ selector = "days", text = "days", type = "number" }]
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        // Over 1 day: yesterday's game is missing too.
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Prod Postgres dumps hourly to S3 from an in-cluster CronJob — the logical
  // complement to the CNPG WAL archive (pitr-health group), in a separate
  // failure domain. The PVC has been lost outright twice (a talosctl upgrade
  // wiping EPHEMERAL, and an HNSW bulk index build OOMing the pod), so the
  // window between "backups quietly stopped" and "we need one" is the whole
  // risk, and for a long time nothing was watching it.
  //
  // On 2026-08-23 the CronJob controller stopped creating jobs for nine hours
  // while the CronJob object itself stayed present and unsuspended. No job
  // failed, because no job ran. A rule on job failures sees nothing; so does a
  // glance at `kubectl get cronjob`, which keeps reporting the LAST SCHEDULE
  // from before the wedge. Success *age* is the only number that moves, which
  // is the same reasoning as the guessr rule above.
  //
  // Deliberately reads the CronJob's success time and not the S3 object: the
  // bucket lives in an account this Grafana holds no credential for. A dump the
  // job reports as successful but that never lands is therefore still unwatched
  // — this rule answers "did the hourly job run", not "is the object there".
  rule {
    name      = "Postgres: prod hourly backup has not succeeded in 2h"
    for       = "15m"
    condition = "C"
    // Alerting, not OK, for the same reason as guessr: the series vanishing is
    // itself the blindness this rule exists to catch — the CronJob deleted, KSM
    // down, or a wrong selector here that would otherwise never fire.
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "prod Postgres has not completed an hourly backup in over 2 hours"
      description = "The postgres-backup CronJob in prod-1-data dumps the prod database to s3://adanalife-prod-1-postgres-backups/hourly/ every hour, and it has not recorded a success in over two hours. The dump is the logical complement to the CNPG WAL archive (pitr-health group) — a separate failure domain, and the only copy that survives a fault in the physical/WAL path itself. Check whether jobs are being created at all with `kubectl -n prod-1-data get jobs --sort-by=.metadata.creationTimestamp` — a gap in the sequence with no Failed job means the CronJob controller stopped scheduling rather than the dump failing, which is a control-plane problem and not a backup one. Confirm what actually landed with `task -d ~/adanalife/infra tripbot:prod:db:backups`. Run one by hand with `kubectl -n prod-1-data create job --from=cronjob/postgres-backup postgres-backup-manual`."
    }
    labels = {
      severity = "critical"
      service  = "postgres"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // Same `or kube_cronjob_created` floor as the guessr rule: a CronJob
        // that has never succeeded emits no last_successful_time series, which
        // would otherwise read as no-data and be indistinguishable from a
        // broken metrics pipeline.
        expr          = "time() - max(kube_cronjob_status_last_successful_time{namespace=\"prod-1-data\", cronjob=\"postgres-backup\"} or kube_cronjob_created{namespace=\"prod-1-data\", cronjob=\"postgres-backup\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        // 7200s is two hours: one missed hourly run plus a full hour of slack,
        // so a single slow or retried dump is not a page. The 15m `for` adds
        // another cushion against a scrape gap landing on the boundary.
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [7200] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // video-pipeline's long passes (coords, embed, transcode) read the corpus off
  // a hard NFS mount. When the NAS's link flaps, the reader blocks in D-state
  // instead of erroring: the process never exits, backoffLimit never trips,
  // nothing restarts or OOMs, and every kube_job_* / kube_pod_* series keeps
  // reading healthy while zero work happens. That cost 9.76 h on 2026-08-05
  // and nothing noticed. Cluster state cannot see a stall, so this reads the
  // one signal that moves: each pass prints one `[i/total]` line per clip.
  //
  // Loki-only on purpose. KSM Job series for stage-1 don't reach the cloud
  // (the marker-label exception above covers CronJobs, not Jobs), so "the Job
  // is active" is inferred from the stream itself: a pod that logged a clip
  // line in the last 12 h, has not printed its `<stage> summary` table, and has
  // logged nothing for 30 min. Keyed on `instance` (pod-level) so one shard
  // finishing never masks a sibling, and a Job retry is a fresh pod rather than
  // a continuation. A pod that died without finishing (OOM, backoffLimit) fires
  // too, which is the right answer — nothing else watches those either.
  //
  // 30 min is the measured cost of the slowest clip class with room to spare:
  // the 2026-08-21/22 embed re-pass logged 8–17 clips/hour per shard
  // (3.5–7.5 min/clip; the summary tables put it at ~267 s/clip), coords ran
  // 22–33 s/clip in the 2026-08-05 pass. A window under a pass's per-clip cost
  // would fire on every slow clip. ponytail: a stall longer than the 12 h
  // activity window resolves itself silently — the page already went out at 30
  // min, and widening the window makes every dead pod ring for that long.
  rule {
    name           = "video-pipeline: a running pass has gone quiet"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK" // no series means no pass is mid-flight and stalled
    exec_err_state = "Error"

    annotations = {
      summary     = "a video-pipeline pass has logged no clip for 30 min without finishing"
      description = "A coords/embed/transcode pod in stage-1 printed clip lines within the last 12 h, has not printed its summary table, and has been silent for 30 min. The usual cause is the corpus NFS mount hanging on a NAS link flap (the reader sits in D-state and the Job looks healthy); the other is the pod dying without finishing. Look at `kubectl -n stage-1 get pods -l app.kubernetes.io/name=video-pipeline` and the pod's logs — a live process with a frozen last line is the NFS stall, and it resumes on its own when the NAS is back (or delete the pod and re-run the shard explicitly, never with --resume). Its `elapsed` figures will count the stall as work."
    }
    labels = {
      severity = "warning"
      service  = "video-pipeline"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "instant" // Grafana reflects the model's queryType back; see the data volume I/O rule
      // The line filters are backtick raw strings: a double-quoted LogQL string
      // processes escapes, so `\[` in one is an invalid char escape and the whole
      // rule fails to parse at evaluation time — which surfaces as DatasourceError,
      // not as a plan or apply failure.
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (instance) (count_over_time({namespace=\"stage-1\", container=~\"coords|embed|transcode\"} |~ `\\[[0-9]+/[0-9]+\\]` [12h])) unless sum by (instance) (count_over_time({namespace=\"stage-1\", container=~\"coords|embed|transcode\"} |~ `\\[[0-9]+/[0-9]+\\]` [30m])) unless sum by (instance) (count_over_time({namespace=\"stage-1\", container=~\"coords|embed|transcode\"} |~ `^(coords|embed|transcode) summary` [12h]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# PITR health — the CNPG WAL archive and base backups watching themselves.
# Since the 2026-08-31 cutover the WAL archive is prod's primary recovery
# path (RPO ≤5min); the hourly dump the batch-health rule watches is the
# logical complement in a separate failure domain. Nothing in the operator
# pages on its own: a cluster whose archiving is broken keeps serving reads
# and writes happily, and `ContinuousArchiving=False` is just a status
# condition nobody looks at — the same "quietly stopped" shape as the dump
# CronJob wedge this file already guards against.
#
# Both rules read the CNPG instance exporter (port 9187, scraped via the
# cluster's inherited prometheus.io annotations), and both are
# no_data_state=Alerting for the standard reason: the series vanishing IS a
# failure — annotations dropped, the keep-allowlist regressed, or the pod
# stopped exposing metrics — and a rule that reads no-data as OK can never be
# told apart from one that works. Consequence: these fire until the metrics
# actually flow, so apply this file only after the prod-1-data Argo sync has
# delivered the pod annotations.
#
# Metric choice notes, verified against the live stage exporter 2026-08-31:
#   * cnpg_collector_last_available_backup_timestamp reads 0 when backups run
#     through the barman-cloud CNPG-I plugin (it mirrors .status fields the
#     plugin path never populates) — the plugin's own
#     barman_cloud_cloudnative_pg_io_last_available_backup_timestamp gauge is
#     the one that moves.
#   * cnpg_pg_stat_archiver_seconds_since_last_archival is NOT a usable
#     staleness signal: archive_timeout only forces a segment switch when WAL
#     was written, so an idle database legitimately goes many hours between
#     archivals (stage read 19h with a healthy archive). The ready-queue
#     depth is activity-independent: a segment sits in `ready` only between
#     switch and upload, seconds when healthy, so any nonzero value that
#     persists means WAL is being produced but not reaching S3.
resource "grafana_rule_group" "pitr_health" {
  name             = "pitr-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Postgres: prod WAL archiving is stalled"
    for            = "30m"
    condition      = "C"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "prod Postgres WAL segments are waiting in the archive ready-queue and not reaching S3"
      description = "The CNPG cluster pg in prod-1-data has had WAL segments sitting in the archiver's ready-queue for over 30 minutes. A healthy archiver drains a segment in seconds, so this means WAL is being produced but not landing in s3://adanalife-prod-1-postgres-wal/ — the PITR recovery point is frozen while the database keeps writing, and RPO degrades toward the hourly logical dump. Read the cluster's view first: `kubectl -n prod-1-data describe cluster pg` (the ContinuousArchiving condition carries the actual barman error), then the instance logs `kubectl -n prod-1-data logs pg-1 | grep -i wal-archive`. Usual suspects: the postgres-wal-s3 credentials (ESO/SSM), S3 reachability, or the barman-cloud plugin pods in cnpg-system. If this fires as NoData instead, the metric pipeline broke: check the pod still carries the prometheus.io scrape annotations and that the values.yml keep-allowlist still lists cnpg_collector_pg_wal_archive_status."
    }
    labels = {
      severity = "critical"
      service  = "postgres"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // value="ready" is the count of segments switched but not yet
        // uploaded; value="done" is history and never drains to zero.
        expr          = "max(cnpg_collector_pg_wal_archive_status{namespace=\"prod-1-data\", value=\"ready\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        // gt 0 rather than a depth threshold: healthy is exactly zero except
        // for the seconds an upload is in flight, and the 30m `for` already
        // absorbs those blips. A depth threshold would just slow detection on
        // a quiet database that switches segments every archive_timeout.
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Base backups are restore *speed* and retention-window health rather than
  // RPO — with the WAL archive intact a stale base still restores to now, it
  // just replays days of WAL and ages toward the 30d object retention. So a
  // warning, not a page: fix-it-today, same tier as the Burrito rules.
  rule {
    name           = "Postgres: prod base backup is over 26h old"
    for            = "15m"
    condition      = "C"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "prod Postgres has not completed a daily base backup in over 26 hours"
      description = "The pg-daily ScheduledBackup in prod-1-data takes a base backup at 04:00Z and the newest one in S3 is now over 26 hours old, so the nightly cycle was missed. PITR still works while WAL archiving is green (the sibling rule), but every restore replays all WAL since this backup, and once it ages past the 30d barman retention the recovery window starts shrinking. Check recent attempts with `kubectl -n prod-1-data get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp` — a Backup stuck without a phase means the plugin never picked it up (barman-cloud pods in cnpg-system); no Backup at all for today means the operator didn't schedule it (ScheduledBackup pg-daily present and not suspended?). Run one now with `task -d ~/adanalife/infra tripbot:prod:db:basebackup`."
    }
    labels = {
      severity = "warning"
      service  = "postgres"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "time() - max(barman_cloud_cloudnative_pg_io_last_available_backup_timestamp{namespace=\"prod-1-data\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        // 26h = the daily cadence plus two hours of slack for a slow or
        // retried 04:00Z run; the 15m `for` cushions scrape gaps on the
        // boundary, same as the hourly-dump rule.
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [93600] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# "Postgres is down" under its own name. Without it the first page for a dead
# database is the WAL rule above firing as NoData half an hour in, titled as an
# archiving fault.
#
# cnpg_collector_up comes from the instance manager, which is the pod's PID 1
# and outlives the postgres process: it reads 0 when the pod is up and postgres
# is not, and the series is absent when the pod is gone. Both are down, so
# no_data_state is Alerting. A scrape that breaks while the database is healthy
# fires this too, as it does the pitr-health pair; "Monitoring: a scrape target
# is unreachable" beside it is what tells the two apart.
resource "grafana_rule_group" "postgres_up" {
  name             = "postgres-up"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name = "Postgres: prod is down"
    // 5m rides out a node reboot (about two minutes to a ready instance) and
    // an operator-driven restart.
    for            = "5m"
    condition      = "C"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "prod Postgres has not answered its own exporter for 5 minutes"
      description = "cnpg_collector_up for the CNPG cluster pg in prod-1-data has read 0, or has been absent, for 5 minutes. The video keeps playing (playout reads a directory), but every database-backed chat command fails, miles wait in memory, a restarted tripbot cannot start (its migrate init container fails), and both gateways leave their Service because /ready pings the token store, which takes chat send down with them. Start with `kubectl --context admin@adanalife-minipc -n prod-1-data get cluster pg` and `get pods`: no pg-1 pod, or one stuck Pending or ContainerCreating, usually means the T5 volume dropped off USB (`describe pod pg-1`, then the node); a running pod with postgres down is in `logs pg-1 -c postgres`. If this fired as NoData while `psql` answers, the scrape broke: the rule 'Monitoring: a scrape target is unreachable' names it."
    }
    labels = {
      severity = "critical"
      service  = "postgres"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "min(cnpg_collector_up{namespace=\"prod-1-data\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# Burrito health — the terraform drift-detection loop watching itself. Burrito
# plans every remote-state workspace hourly and is the only thing that
# reports drift between applies, so a Burrito that has quietly stopped working
# reads exactly like "no drift anywhere" — the failure this group exists for.
#
# Which series to alert on was picked by looking at what actually moved during
# a real 40-minute outage on 2026-08-21, not by metric name. During it, every
# run failed on a missing git bundle, and:
#
#   * burrito_terraform_layer_status never once reported status="error". Layers
#     keep reporting the status of their last *completed* plan, so three of them
#     sat on stale success/warning for the whole window. An error-only rule
#     would have stayed silent.
#   * burrito_runs_failed_total never appeared. It is a CounterVec, so it emits
#     no series until a run reaches the terminal failed state — and these runs
#     retried instead, never exhausting terraformMaxRetries. Alerting on it
#     would have waited for retries to run out, if they ever did.
#   * burrito_runs_by_status{status="Retrying"} was the one series that tracked
#     the outage, because a run wedged mid-flight sits in exactly that state.
#
# So the first rule watches Retrying and the second keeps error as a
# complementary signal for the ordinary case: terraform itself failing on a
# layer that does complete its run. Both are warnings — no viewer sees this, and
# a paused drift loop is a "fix it today" problem rather than a wake-up.
#
# The third rule closes the blind spot the first two share: a layer Burrito
# stopped scheduling at all retries nothing and errors on nothing, so only the
# age of the last completed plan moves. It is the console's number rather than
# Burrito's, which is the point — it survives Burrito being the thing that died.
#
# The last rule is the terraform twin of "Argo CD app OutOfSync for over a day":
# a layer whose plan has been non-empty for a day is a merged change nobody
# applied. Everything Grafana is a terraform resource, so that includes an alert
# rule that is merged, reviewed and not yet watching anything.
#
# burrito_runs_by_status reaches the cloud only because the keep-regex in
# k8s/monitoring/prod-1/values.yml names it, same as
# burrito_terraform_layer_status. That allowlist is load-bearing: with
# no_data_state OK, a dropped family reads as "nothing wrong".
resource "grafana_rule_group" "burrito_health" {
  name             = "burrito-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name = "Burrito runs stuck retrying (drift detection has stalled)"
    # 20m is three of Burrito's 10s reconcile rounds' worth of patience past the
    # point a transient retry clears. One plan pod died on an `etcdserver:
    # request timed out` and retried clean well inside a minute, so a shorter
    # window would page on minipc control-plane hiccups.
    for            = "20m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "Burrito has had a run retrying for 20m — terraform drift detection is stalled and reporting stale results"
      description = "burrito_runs_by_status{status=\"Retrying\"} has been above zero for 20m. A run that keeps retrying means Burrito cannot complete a plan, and every layer keeps serving the result of its last *successful* one — so the UI, the console's terraform panel and the drift alert below all read green off stale data. Read the reason from the controller: `kubectl -n burrito-system logs deploy/burrito-controllers | grep -i error`. Known causes: the git bundle for the current revision is missing from the datastore (`bundle for revision <sha> not found`, fixed by clearing the repository's branches), a layer's AWS credential expired, or the datastore cannot reach its bucket. no_data is OK because the gauge emits no series at all when nothing is retrying, which is the healthy state."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum(burrito_runs_by_status{status=\"Retrying\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name = "Burrito layer plan or apply failed"
    # by (layer_name) so the notification names the workspace; a failure on core
    # and one on prod-1 are different problems.
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "Burrito layer {{ $labels.layer_name }} last plan or apply failed — that workspace's drift is unknown"
      description = "burrito_terraform_layer_status{layer_name=\"{{ $labels.layer_name }}\", status=\"error\"} has been set for 15m: the layer completed a run and terraform reported failure, so this workspace's real drift is unknown until it plans clean again. Read the run log from the UI at https://burrito.prod.whereisdana.today, or from the datastore bucket (layers/burrito/{{ $labels.layer_name }}/<run>/<attempt>/run.log). A failure on core, platform or prod-1-data is a plan failure by construction — those layers hold a read-only credential and cannot apply. no_data is OK: the gauge drops the error label entirely once a layer recovers."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (layer_name) (burrito_terraform_layer_status{status=\"error\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name = "Terraform layer has had an unapplied plan for a day"
    # A share of the day rather than `for = "24h"` on the bare series: every
    # layer passes through status="warning" for a sample or two each hourly
    # round (about 2% of a day when its plan is empty), and a controller restart
    # or one missed scrape would reset a day-long pending clock. A layer with a
    # non-empty plan holds the status for all but the samples it spends
    # `running`, about 97% of a day, so 90% separates the two with room on both
    # sides.
    # A notice, so it stays off the phone and the Live Activity: a plan a day
    # old is usually an apply that is simply queued. The week-long rule after
    # it is the one that pages.
    # The denominator is the scrape count of the controller itself, summed so a
    # restarted pod's two `up` series still make one scalar.
    for            = "1h"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "Terraform layer {{ $labels.layer_name }} has had an unapplied plan for a day — a merged change is not live"
      description = "burrito_terraform_layer_status{layer_name=\"{{ $labels.layer_name }}\", status=\"warning\"} has held for over 90% of the last 24h: Burrito's hourly plan for this workspace keeps coming back non-empty. Usually that is a merged change waiting for its apply — on the platform layer that includes alert rules and dashboards, which watch nothing until then. Read the plan in the UI at https://burrito.prod.whereisdana.today, then apply the workspace from a laptop (`task tf:{core,platform,stage,prod,prod-data}:apply` in the infra repo). If nothing was merged, the plan is real drift: something changed the resource out of band. no_data is OK: the gauge drops the warning label once the plan is empty."
    }
    labels = {
      severity = "notice"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (layer_name) (count_over_time(burrito_terraform_layer_status{status=\"warning\"}[24h])) / scalar(sum(count_over_time(up{job=\"burrito-controllers\"}[24h])))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0.9] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name = "Terraform layer has had an unapplied plan for a week"
    # A plan pending now and pending a week ago, with no empty plan in between.
    # The day-long rule's share can't say this over a week: a layer that merges
    # and applies daily spends most of the week pending with nothing in it older
    # than hours. The look back a week keeps a layer added since then quiet.
    for            = "1h"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "Terraform layer {{ $labels.layer_name }} has had an unapplied plan for a week — a merged change is not live"
      description = "burrito_terraform_layer_status{layer_name=\"{{ $labels.layer_name }}\", status=\"warning\"} held a week ago and holds now, with no status=\"success\" sample between: Burrito's hourly plan for this workspace has not come back empty once in 7 days. Usually that is a merged change waiting for its apply — on the platform layer that includes alert rules and dashboards, which watch nothing until then. Read the plan in the UI at https://burrito.prod.whereisdana.today, then apply the workspace from a laptop (`task tf:{core,platform,stage,prod,prod-data}:apply` in the infra repo). If nothing was merged, the plan is real drift: something changed the resource out of band. no_data is OK: the gauge drops the warning label once the plan is empty."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (layer_name) (count_over_time(burrito_terraform_layer_status{status=\"warning\"}[1h])) and sum by (layer_name) (count_over_time(burrito_terraform_layer_status{status=\"warning\"}[1h] offset 7d)) unless sum by (layer_name) (count_over_time(burrito_terraform_layer_status{status=\"success\"}[7d]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  # How hard the plan loop is working, which the rules above cannot say: they
  # tell a stuck layer from a healthy one, not one slow retry from a loop that
  # starts a new pod every few seconds. Each pod is etcd writes on a node whose
  # disk is the bottleneck, so the count is the load.
  #
  # Distinct pods seen in the namespace over an hour, from kube_pod_info (on
  # the cloud keep-list already). Counting over the hour catches a failed pod
  # that was collected before anyone looked. The steady reading is 30: the 25
  # finished pods Burrito keeps, plus one new plan per layer. December 2026's
  # p99 was 36 and its peak 51, so 60 is about 35 new pods in an hour against
  # the usual five, and 30m of it is a loop rather than a burst of pushes.
  rule {
    name           = "Burrito is starting plan pods far faster than usual"
    for            = "30m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "OK"

    annotations = {
      summary     = "Over 60 Burrito pods seen in the last hour, for 30m (30 is normal)"
      description = "More than 60 distinct pods have run in the burrito namespace in the last hour, and that has held for 30 minutes. The normal reading is 30: the 25 finished pods Burrito keeps plus five new plans an hour, so this is about 35 new pods in an hour. Each pod is a burst of etcd writes, and a retry loop here has stalled the control plane before. See which layer is looping with `kubectl --context admin@adanalife-minipc -n burrito get pods --sort-by=.metadata.creationTimestamp | tail -20` and read the newest pod's log for why its plan fails. If several terraform pull requests were just pushed, this may be their plans, and it clears by itself."
    }
    labels = {
      severity = "warning"
      service  = "burrito"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "count(count_over_time(kube_pod_info{namespace=\"burrito\"}[1h]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [60] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# Argo CD health — an Application that has not read Synced for a day. Many of
# the Applications on the minipc Argo are manual-sync (the data and supporting
# units, the prod obs holdouts, and most of the platform charts), so a
# merged, CI-green change to one of them stays undelivered until someone clicks
# Sync, and nothing else reports it: Argo's own notifications fire on a failed
# sync or degraded health, and an undelivered change is neither. An autosynced
# app that cannot converge lands here too, which is the other reason nothing is
# excluded.
#
# The match is "not Synced" rather than OutOfSync: an app Argo cannot compare
# reads Unknown (a ComparisonError), and that app receives nothing merged
# either, with no diff to show for it.
#
# A day rather than minutes because a manual-sync change waiting for its apply
# is normal for hours; this is the "it has been forgotten" signal, not the
# "a sync is pending" one. Grouped by name only, so a health_status flip, or a
# move between OutOfSync and Unknown, on the same app does not reset the clock.
#
# argocd_app_info reaches the cloud only because the keep-regex in
# k8s/monitoring/prod-1/values.yml names it, and is scraped only because
# k8s/argo-cd/values.yml annotates the application controller pod.
resource "grafana_rule_group" "argocd_health" {
  name             = "argocd-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Argo CD app OutOfSync for over a day"
    for            = "1d"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "Argo CD app {{ $labels.name }} has not been Synced for 24h — a merged change is not live, or Argo cannot compare the app"
      description = "argocd_app_info{name=\"{{ $labels.name }}\"} has read a sync_status other than Synced for 24h. Unknown means Argo could not compare the app at all (a ComparisonError: a repo path, manifest or CRD it cannot render) — read the condition with `argocd app get {{ $labels.name }} --core` and fix that first, since nothing merged reaches the app until it clears. OutOfSync means what git declares for this Application differs from what runs in the cluster. On a manual-sync app (no `automated` block) this is a merged change nobody synced — read the diff with `argocd app diff {{ $labels.name }} --core` (or the UI at https://argocd-prod.tail020deb.ts.net/applications/{{ $labels.name }}), then sync it. On an autosynced app it is a sync that keeps failing or a benign diff that wants an ignoreDifferences entry so OutOfSync keeps meaning real drift. no_data is OK: the series is absent until the application controller is scraped, and a controller restart resets the 24h clock rather than firing."
    }
    labels = {
      severity = "warning"
      service  = "argocd"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (name) (argocd_app_info{sync_status!=\"Synced\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Control-plane restart-churn alerts — the breadth signal that separates "one
// operator is crashlooping" from "the API server is dropping out from under
// every leader-elected controller at once".
//
// The shape this catches, measured 2026-08-24: seven containers in four
// unrelated namespaces — cnpg's manager, the barman-cloud plugin,
// cilium-operator, alloy-operator, burrito-controllers, and BOTH
// kube-scheduler and kube-controller-manager — terminated within five seconds
// of each other (17:36:11Z–17:36:16Z), with identical restart counts. Three
// independent operators dying together is a lost leader-election lease; the
// two static control-plane pods going with them says the apiserver itself was
// unreachable, not that three controllers each have a bug.
//
// Why breadth and not a per-container rate: any single container's restart
// count is unremarkable in isolation and a per-pod threshold would need one
// exemption per chatty operator. Counting how many *distinct* platform
// containers restarted in the same window keys directly on the thing that
// makes this a control-plane fault rather than an application one.
//
// The `max by (namespace, pod, container)` is load-bearing, not defensive:
// several Alloy instances scrape kube-state-metrics, so each container yields
// one series per scraper `instance`. A `sum` would multiply the count by the
// number of collectors; `max` collapses the duplicates back to one per
// container. (Confirmed: alloy-operator appears under two `instance` values,
// one carrying the increase and one reading zero.)
//
// Namespaces are the platform layer only. App namespaces (prod-1, stage-1) are
// deliberately excluded — a restarting app pod is the app's problem and
// already has its own coverage, and including them would let a single
// crashlooping workload trip a control-plane alert.
resource "grafana_rule_group" "control_plane_health" {
  name             = "control-plane-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  // Tier zero: the cause. Warning → Discord.
  //
  // The two rules below count controllers bouncing; this one names why. etcd
  // fsyncs its write-ahead log before acknowledging a write, and that fsync
  // blocks the raft loop — so a slow disk stops etcd answering at all, the
  // lease holders miss their 5s deadline, and the lockstep round below is the
  // downstream echo rather than a fault of its own.
  //
  // Counted, not quantiled. The stalls that cost etcd its lease are a thin
  // fraction of fsyncs — roughly 0.4% of them — so they sit above the 99th
  // percentile and a p99 threshold cannot see them at all. Measured on this
  // node 2026-09-11: p99 27ms and median 3ms while fsyncs were crossing a full
  // second 8-22 times every fifteen minutes, and kube-scheduler lost its lease
  // on a 5s timeout 18 seconds after taking it. A p99 rule reads `normal`
  // through exactly that, which is a false negative and worse than no rule.
  //
  // So the condition counts fsyncs slower than 1.024s per hour — `le="1.024"`
  // is a real bucket boundary in etcd's histogram, and subtracting it from
  // `+Inf` is the count above it. Both sides need their own `sum()`: without
  // it the two series carry different `le` labels and the subtraction matches
  // nothing and returns empty. Unlike a quantile this does not move with
  // request volume, so it means the same thing under CI load and at idle.
  //
  // Threshold 10/hr. A drive meeting etcd's 10ms healthy ceiling produces
  // essentially none of these, so the bar only has to clear the occasional
  // blip; this node reads 62/hr. One consequence worth knowing: a reboot's
  // re-convergence churn keeps the hourly count elevated for an hour after it,
  // so a fresh boot does trip this. That is left alone deliberately — the
  // drive trips it anyway, and suppressing it would reintroduce the blindness
  // this rule exists to fix.
  //
  // Firing continuously means the disk is the finding, not the symptom.
  rule {
    name           = "etcd: WAL fsync stalling past the lease deadline"
    for            = "10m"
    condition      = "C"
    no_data_state  = "NoData"
    exec_err_state = "Error"

    annotations = {
      summary     = "etcd WAL fsyncs crossing 1s more than 10 times an hour — the disk is stalling the control plane"
      description = "etcd cannot acknowledge a write until its WAL fsync returns, and that fsync blocks the raft loop, so this latency is what the leader-elected controllers experience as an unresponsive API server. Past ~5s it guarantees a lost lease; well below that it already produces the 5s request timeouts behind the sibling `k8s: platform controllers restarting in lockstep` rule. Read the count via the fsync link, not a quantile — these stalls are ~0.4% of fsyncs, so p99 and the median both stay healthy right through them and tell you nothing. Compare against the median (a few ms even while stalling): a flat median with a fat over-1s count is a drive that stalls intermittently rather than one that is uniformly slow. Then check whether CI is running (`kubectl --context admin@adanalife-minipc -n arc-runners get pods`), since the ARC pool is the heaviest writer on the box, and the node's I/O pressure with `talosctl -n minipc.whereisdana.today read /proc/pressure/io` — a high `full` average means every task is blocked on the disk, not just etcd. no_data means the scrape is gone rather than the disk being healthy: etcd serves these on a plaintext listener that only exists while `cluster.etcd.extraArgs.listen-metrics-urls` is in the machine config, and that setting only takes effect on an etcd restart, which in practice means a node reboot."
      link        = local.etcd_fsync_link
    }
    labels = {
      severity = "warning"
      service  = "k8s"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum(increase(etcd_disk_wal_fsync_duration_seconds_bucket{le=\"+Inf\"}[1h])) - sum(increase(etcd_disk_wal_fsync_duration_seconds_bucket{le=\"1.024\"}[1h]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [10] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Tier one: how often the lockstep bounce happens. Warning → Discord.
  //
  // The lease holders on this node — kube-scheduler, kube-controller-manager,
  // cilium-operator, cnpg's manager and its barman-cloud plugin,
  // alloy-operator, burrito-controllers — all self-terminate when they lose
  // their lease, so a single etcd fsync stall past the 5s lease deadline exits
  // all of them together. One such round scores ~7 restarts, and rounds are
  // the unit worth counting.
  //
  // Counting *distinct containers* cannot discriminate here. Measured over the
  // 14 days to 2026-09-07, the number of containers with more than one restart
  // in the trailing hour reads 6-8 almost continuously: the flapping is
  // chronic, not episodic, so a breadth threshold is saturated and the rule
  // that used one sat in `pending` through 24h of it without ever firing.
  // What varies is the rate. Sampled hourly over the same 14 days, a quiet
  // hour is 0, an ordinary round is 7, and the bad hours read 15, 21, 22, 23
  // and 65. Above 20 is three rounds inside one hour — about four firings a
  // fortnight, all on days the node was genuinely struggling.
  //
  // `for = 15m` only asks the burst to still be visible an evaluation window
  // later; it needs no longer, because the query looks back an hour and a real
  // burst holds the value up for the rest of that hour anyway.
  //
  // A node reboot restarts far more than this set at once and trips the
  // threshold too, but it has its own rule in host-lifecycle — check whether
  // "minipc rebooted" is firing before chasing this one.
  rule {
    name           = "k8s: platform controllers restarting in lockstep"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Over 20 platform container restarts in the last hour — the control plane is losing its leases repeatedly"
      description = "The leader-elected platform controllers exit when they lose their lease, so they bounce together whenever the API server or etcd stalls; this rule fires when that has happened three or more times inside an hour. Confirm the shape first — `kubectl --context admin@adanalife-minipc get pods -A --sort-by=.status.startTime` should show cnpg, cilium-operator, alloy-operator, burrito-controllers and the static control-plane pods restarting at the same timestamps. If instead one pod is crashlooping on its own, this is the wrong rule and that pod's logs are the answer. Then check whether the node bounced (the sibling \"minipc rebooted\" alert): if it did, this is fallout and resolves itself. If it did not, the suspect is etcd fsync latency on a single-node control plane, which the sibling `etcd: WAL fsync stalling past the lease deadline` rule now measures directly — read it first. Heavy disk writers are a known trigger: CI on the ARC pool writes through the T5. Discount a fsync reading taken just after a boot, though — etcd's first ten minutes back read a 2-3.5s p99 while the control plane re-converges, then settle to 27ms, so that number describes the re-convergence rather than the drive."
      link        = local.control_plane_restarts_link
    }
    labels = {
      severity = "warning"
      service  = "k8s"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum(increase(kube_pod_container_status_restarts_total{namespace=~\"kube-system|cnpg-system|monitoring|burrito-system|argocd|external-secrets|tailscale\"}[1h]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [20] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Tier two: storm. Critical, so it escalates to ntfy alongside Discord.
  //
  // Threshold 20 against the 08-23 peak, which held 44 for an hour and decayed
  // through 25 to 19. The elevated-but-survivable state the warning covers
  // tops out around 16, so 20 separates "the control plane is unhappy" from
  // "the control plane is gone" without needing a second signal.
  //
  // `for = 0m` on purpose: at this magnitude the first evaluation is already
  // enough, and the two hours tier one waits would be two hours of a control
  // plane that cannot react to a failing Postgres.
  rule {
    name           = "k8s: control plane in a restart storm"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Over 20 platform containers restarted in the last hour — control plane is not holding"
      description = "This is the 2026-08-23 shape: 44 distinct platform containers restarting inside one hour. At this rate nothing that depends on a controller is reliable — cnpg will not react to a failing Postgres, Argo will not sync, and the ARC runners will thrash. `pg_dump` prod and stage first, because a control plane this unstable usually means the node underneath it is unstable too and repeated unclean Postgres stops are how a database gets lost. Then check whether the node is rebooting (the \"minipc rebooting repeatedly\" alert) — if it is, chase that instead, because this is downstream of it. If the node is up, the control plane is failing on its own: read etcd health and disk latency before anything else."
      link        = local.control_plane_restarts_link
    }
    labels = {
      severity = "critical"
      service  = "k8s"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 3600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "count(max by (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace=~\"kube-system|cnpg-system|monitoring|burrito-system|argocd|external-secrets|tailscale\"}[1h])) > 1)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [20] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Rollout health — a new pod that can never start because its image won't pull.
//
// The 2026-09-29 shape: platform-gateway's v1.38.0 release job never ran (an
// Actions budget block, zero steps), so the tag existed and Argo rolled the
// three prod gateway Deployments to an image nobody pushed. The old ReplicaSet
// kept serving, so no stream, probe or error rate moved; Argo read Degraded and
// the new pods sat in ImagePullBackOff for 21 hours until a health check
// happened to look. The release workflow's own failure alert was a job in the
// same blocked run, so it never fired either.
//
// kube_pod_container_status_waiting_reason is allowlisted into the cloud for
// this rule (k8s/monitoring/prod-1/values.yml); kube-state-metrics emits it only
// for a container that is waiting, so the series is small. `max by (namespace,
// pod, container)` collapses the duplicate scrapers the control-plane group
// documents. `for = 30m` outlasts a slow pull and the image-gate Jobs, which
// retry while a just-cut release is still publishing.
resource "grafana_rule_group" "rollout_health" {
  name             = "rollout-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "k8s: a prod pod cannot pull its image"
    for            = "30m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.namespace }}/{{ $labels.pod }} ({{ $labels.container }}) has been unable to pull its image for 30m"
      description = "A prod container has sat in ErrImagePull / ImagePullBackOff for half an hour. When the Deployment's previous ReplicaSet is still serving, nothing user-facing is down yet, but the release it was rolling out never landed and the next restart of an old pod will not come back. Read the image the pod wants (`kubectl --context admin@adanalife-minipc -n {{ $labels.namespace }} get pod {{ $labels.pod }} -o jsonpath='{.spec.containers[*].image}'`), then check whether that tag was ever published: the usual cause is a release workflow whose build job failed or never started (an Actions budget block reads as zero steps). Re-running the release's failed jobs republishes it: `gh run rerun <run-id> --repo adanalife/<repo> --failed`."
    }
    labels = {
      severity = "warning"
      service  = "k8s"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (namespace, pod, container) (kube_pod_container_status_waiting_reason{namespace=~\"prod-1|prod-1-data\", reason=~\"ErrImagePull|ImagePullBackOff\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// ARC self-hosted runner health. The fleet's CI runs on the runner scale set
// in arc-systems/arc-runners on this same mini-PC, so a broken listener stops
// every repo's checks at once — and does it silently, because GitHub shows the
// jobs as queued rather than failed and nothing in the cluster is unhealthy.
//
// The 2026-08-23 shape: a listener CRD defect left jobs queued for ~9h with
// zero signal. Registered runners read healthy, no check went red, and no rule
// covered the gap between "a job was handed to us" and "a runner picked it up".
resource "grafana_rule_group" "ci_health" {
  name             = "ci-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  // Work assigned to the scale set with nothing executing it. `gha_assigned_jobs`
  // is what the listener has accepted from GitHub and `gha_running_jobs` is what
  // a runner has actually started, so assigned-without-running is the queue that
  // never drains — the one state a queued job in GitHub's UI cannot be told from
  // a slow one.
  //
  // The `and` yields no series whenever CI is idle or healthy, which with
  // no_data_state = OK is what keeps the rule quiet: it has an opinion only
  // while work is outstanding. Aggregated `by (job)` so a second scale set
  // (an arm64 one, say) alerts on its own queue instead of being masked by a
  // busy sibling.
  //
  // 15m against the measured baseline: over the three days to 2026-08-24 the
  // condition was true 76 times at 1-minute resolution and lasted 15 minutes
  // exactly once — a window where `gha_registered_runners` fell to zero with a
  // job still assigned, which is the fault this rule is for. Ordinary runner
  // startup holds it true for 4-7 minutes, well clear.
  rule {
    name           = "CI queued with nothing running"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "CI jobs assigned to the runner scale set with none running for 15m — every repo's checks are stuck"
      description = "The ARC listener has jobs from GitHub but no runner has started one for 15 minutes. On GitHub these look queued, not failed, so nothing goes red and the wait is invisible until someone notices a PR that never checked out. Read the listener first — `kubectl --context admin@adanalife-minipc -n arc-systems logs deploy/arc-amd64-listener` (a CRD or API-version defect shows up here as a reconcile error, and this is the shape that cost ~9h on 2026-08-23), then the controller in the same namespace. `kubectl --context admin@adanalife-minipc -n arc-runners get pods` shows whether runner pods are being created at all: none means the listener is not asking for them, Pending means the node cannot schedule them. Do not read `gha_registered_runners` as reassurance — it read healthy throughout the 2026-08-23 stall."
      link        = local.ci_runners_panel_link
    }
    labels = {
      severity = "warning"
      service  = "ci"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(sum by (job) (gha_assigned_jobs) > 0) and (sum by (job) (gha_running_jobs) == 0)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Visibility canary for the rule above. That rule is no_data_state = OK and
  // keys on `assigned > 0`, so a listener that has stopped reporting at all
  // makes it quiet rather than loud — the 2026-08-23 stall was exactly that
  // shape, where the broken component *was* the listener and a listener not
  // accepting jobs reports no queue. absent() turns lost visibility into a page
  // instead of leaving it indistinguishable from an idle CI.
  //
  // no_data_state = OK is correct: while the series is present, absent() returns
  // nothing, which Grafana reads as no-data for ref A — that is the healthy case.
  // exec_err = Alerting because a datasource error is also a loss of visibility.
  //
  // 10m against the measured baseline (Grafana Cloud, the 7 days to 2026-09-07):
  // the longest contiguous absence in any 15-minute window was 1 minute, and a
  // day holds at most 6 such gaps, none adjacent — isolated scrape misses. 10m
  // therefore clears both ordinary scrape jitter and a listener rollout by an
  // order of magnitude, while keeping the blind window well inside the ~9h this
  // rule exists to shorten.
  //
  // One absent() per scale set, joined with `or`: absent() cannot be grouped,
  // and a bare absent(gha_assigned_jobs) stays false while either listener
  // still reports, so one dying would be masked by the other. An equality
  // matcher carries its label onto the result, which is how the summary names
  // the scale set. A new scale set in k8s/arc/runners/ needs its term here.
  //
  // One shape neither rule can see: a GitHub-side dispatch failure, where runs
  // sit queued with zero jobs created. Our side reads honestly — assigned is 0,
  // the series is present — so both stay false. That signal only exists on
  // GitHub's side, which is why githubstatus.com is the first check when jobs
  // queue fleet-wide and the runner metrics look healthy.
  rule {
    name           = "CI listener metrics absent (lost visibility)"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Alerting"

    annotations = {
      summary     = "No gha_assigned_jobs from the {{ $labels.job }} listener for 10m — the CI queue rule is blind for that pool"
      description = "gha_assigned_jobs has been absent for 10m, so nothing can tell a stuck CI queue from an idle one and the *CI queued with nothing running* rule cannot fire. This is a lost-visibility page, not a stuck-queue page. Check the listener is up and scraped — `kubectl --context admin@adanalife-minipc -n arc-runners get pods -l app.kubernetes.io/component=runner-scale-set-listener` and its logs; then the metrics path, since the series reaches Grafana Cloud through the k8s-monitoring scrape and an allowlist that has dropped series before. A listener that is merely refusing work still reports, so an absent series means the exporter or the scrape is gone rather than CI being idle."
      link        = local.ci_runners_panel_link
    }
    labels = {
      severity = "warning"
      service  = "ci"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "absent(gha_assigned_jobs{job=\"arc-amd64\"}) or absent(gha_assigned_jobs{job=\"arc-release\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Runner-pool saturation: more work accepted than there are runners to run
  // it. The scale set is capped at maxRunners = 2, so a third assigned job
  // waits for a slot with nothing wrong anywhere — the console's runner panel
  // paints this amber, and this rule is what says it out loud at 3am.
  //
  // The right-hand side is the cap itself, maxRunners in
  // k8s/arc/runners/values.yml — change the two together. `gha_max_runners`
  // would carry it, but it does not reach Grafana Cloud (the k8s-monitoring
  // keep-list carries assigned/running jobs and registered/busy runners only,
  // and the rules evaluate against the cloud). `gha_registered_runners` is no
  // stand-in with `minRunners: 0`: the pool idles at zero registered, so every
  // job is assigned before its ephemeral runner registers, and that scale-up
  // window alone held assigned-above-registered for 10+ minutes on 15 minutes'
  // worth of samples in the 14 days to 2026-10-05 — one slow image pull from
  // paging on a pool that isn't full. Against the cap, the same 14 days were
  // over it for 28 minutes total and never for 5 minutes straight, so 15m
  // separates a burst from a pool that is genuinely full.
  //
  // Aggregated `by (job)` for the same reason as the queue rule above: a second
  // scale set gets its own verdict rather than being averaged into a busy
  // sibling's.
  rule {
    name           = "CI runner pool saturated"
    for            = "15m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "More CI jobs assigned than the runner pool has runners, for 15m — jobs are waiting on capacity"
      description = "gha_assigned_jobs has exceeded the pool's cap of 2 runners on {{ $labels.job }} for 15 minutes: the scale set is full and work is queueing behind it. Nothing is broken — this is the pool doing its job at its ceiling — so the question is whether the ceiling is right. `kubectl --context admin@adanalife-minipc -n arc-runners get pods` shows the runners that are up against `maxRunners` in k8s/arc/runners/values.yml, and the runner panel shows how long the backlog has been standing. Raising maxRunners costs mini-PC CPU that the stream shares, so prefer waiting out a burst (a fleet-wide dependency bump, several PRs pushed together) over widening the pool for it. If assigned is high with *no* runner running, read the *CI queued with nothing running* alert instead — that one is a fault, this one is a queue."
      link        = local.ci_runners_panel_link
    }
    labels = {
      severity = "warning"
      service  = "ci"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (job) (gha_assigned_jobs) > 2"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Generic error-rate backstop for the prod components that have no watchdog
// or liveness metric of their own to page on. The rules above key on a
// specific failure each; this one keys on the shape every loud failure
// shares — a component logging at error level far above its idle rate — so
// a new retry loop pages before it has its own rule. The 2026-08-24 YouTube
// egress loop is the model: ~294 tripbot errors in 24h, ~400 Sentry events,
// and no rule fired for 17 hours because no metric it watched moved.
//
// 20 per 3h per service against the measured baseline (2026-08-10 → 08-23,
// Loki): a quiet prod day peaks at 9 tripbot errors in any 3h bucket and 18
// for onscreens-server; the two incident days read 30-42 (the 08-23 reboot
// storm) and ~50 (the 08-24 loop). A 3h window rather than 1h because the
// loop's rate was ~17/h — steady, not bursty — and a 1h threshold low
// enough to see it sits inside the idle noise. Warning, not critical: the
// specific rules own paging, and this fires for whatever they missed.
//
// Loki bills bytes scanned by the stream selector, so this keeps the
// selector to the prod environment and does the level filtering after it.
resource "grafana_rule_group" "error_rate" {
  name             = "error-rate"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Prod: sustained error-level logging"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "A prod service has logged 20+ errors in the last 3h — several times its idle rate"
      link        = local.tripbot_sentry_link
      description = "{{ $labels.service_name }} logged more than 20 error-level lines in 3h on prod-1; a quiet day peaks under 10 per 3h for tripbot and under 20 for onscreens-server, so this is a component failing loudly on a loop rather than background noise. Nothing more specific has paged, or you would be reading that alert instead — start from the errors themselves: Loki `{deployment_environment=\"prod-1\", service_name=\"{{ $labels.service_name }}\"} | detected_level=\"error\"` for the repeating line, then Sentry for the grouped issue. A retry loop that is not converging (the watchdog re-forcing the same recovery, an egress start the platform keeps refusing) is the usual shape; fix the thing it is retrying against rather than the retry."
    }
    labels = {
      severity = "warning"
      service  = "{{ $labels.service_name }}"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 10800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "instant"
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_name) (count_over_time({deployment_environment=\"prod-1\"} | detected_level=\"error\" [3h]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [20] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# A chat flood. tripbot reads chat one message at a time and waits on Helix for
# each reply, so a crowd shows up as lag, never as errors, and nothing else
# pages. The threshold comes from 30 days of prod (VictoriaMetrics, to
# 2026-12-11): the busiest 5 minutes held 17 lines on Twitch and 2 on YouTube,
# so 150 is ~9× the month's peak — a raid or a front-page moment, not a busy
# evening. Critical so it reaches the phone, with the console's emergency page
# in the summary because ntfy shows only the summary.
resource "grafana_rule_group" "chat_activity" {
  name             = "chat-activity"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Tripbot: chat flood"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ printf \"%.0f\" (index $values \"A\").Value }} chat lines in 5 min — levers at https://console.prod.whereisdana.today/emergency"
      description = "tripbot_chat_messages_total rose by more than 150 on one platform in five minutes; the 30-day peak was 17. The bot answers chat serially, so replies are already lagging. The console's emergency page has slow mode, follower-only and the emergency.* switches."
    }
    labels = {
      severity = "critical"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (increase(tripbot_chat_messages_total{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [150] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

# Good activity: a crowd arriving, read as news rather than trouble. Each rule is
# labelled notify=good-news (no severity), which the root policy sends to the
# phone at default priority plus a Discord copy. Thresholds are a few times the
# prod peaks as of 2026-12-12: 8 Twitch viewers (one day of the gauge, which
# platform-gateway 1.47 added), 27 chat lines in 15 minutes and 2 follows in an
# hour (30 days, VictoriaMetrics). The chat threshold sits well under the
# chat-flood page (150 in 5 minutes), so the good news lands first.
locals {
  good_activity = {
    viewers = {
      name    = "Good news: viewers arriving"
      expr    = "max by (platform) (platform_gateway_viewers{namespace=\"prod-1\"})"
      above   = 25
      summary = "{{ printf \"%.0f\" (index $values \"A\").Value }} watching on {{ $labels.platform }}"
    }
    chat = {
      name    = "Good news: chat is busy"
      expr    = "sum by (service_platform) (increase(tripbot_chat_messages_total{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[15m]))"
      above   = 60
      summary = "{{ printf \"%.0f\" (index $values \"A\").Value }} chat lines in 15 min on {{ $labels.service_platform }}"
    }
    follows = {
      name    = "Good news: a run of follows"
      expr    = "max by (platform) (delta(platform_gateway_followers{namespace=\"prod-1\"}[1h]))"
      above   = 5
      summary = "{{ printf \"%.0f\" (index $values \"A\").Value }} new followers in the last hour on {{ $labels.platform }}"
    }
  }
}

resource "grafana_rule_group" "good_activity" {
  name             = "good-activity"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  dynamic "rule" {
    for_each = local.good_activity
    content {
      name           = rule.value.name
      for            = "5m"
      condition      = "C"
      no_data_state  = "OK"
      exec_err_state = "Error"

      annotations = {
        summary     = rule.value.summary
        description = "Not a problem: the audience is up. If it keeps climbing, the console's emergency page (https://console.prod.whereisdana.today/emergency) has the chat levers."
      }
      labels = {
        notify  = "good-news"
        service = "tripbot"
      }

      data {
        ref_id = "A"
        relative_time_range {
          from = 3600
          to   = 0
        }
        datasource_uid = data.grafana_data_source.prometheus.uid
        model = jsonencode({
          refId         = "A"
          expr          = rule.value.expr
          instant       = true
          intervalMs    = 60000
          maxDataPoints = 43200
        })
      }
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"
        relative_time_range {
          from = 0
          to   = 0
        }
        model = jsonencode({
          refId      = "C"
          type       = "threshold"
          expression = "A"
          conditions = [{
            type      = "query"
            evaluator = { type = "gt", params = [rule.value.above] }
            operator  = { type = "and" }
            query     = { params = ["A"] }
            reducer   = { type = "last", params = [] }
          }]
        })
      }
    }
  }
}

// Console access requests. The console admits a Twitch login only once it's in
// the principals table or the owner granted it a tier from the settings page;
// anything else is refused with the reason logged, and an unlisted login is
// queued for approval rather than turned away. The push notification the
// console sends on a first knock is the fast path — this rule is the durable
// one: it keeps saying so while the login is still waiting, and it catches a
// login the owner already denied coming back.
# Application latency, read off tripbot's two OTel histograms. Both panels
# live on dashboard 12 (app-latency); these rules alert on the same series.
# Thresholds come from a week of prod (2026-10-07 → 10-14, VictoriaMetrics):
#   - DB: the worst 5-minute p95 across every operation was 14 ms, and the
#     per-operation 7-day p95s sit at 1–8 ms. 100 ms is 7× the weekly worst
#     and still well under what a viewer would feel on a command.
#   - Commands: a p95 threshold does not work here — most commands run a
#     handful of times an hour, so a 5-minute p95 is one sample, and the
#     designed latencies differ by command (!find's model hop is ~5 s,
#     !state ~0.25 s). What never happens by design is a command past the
#     histogram's top bucket: three in the week (!find twice, !state once).
#     So the rule counts those, and fires on two or more in ten minutes so a
#     lone straggler stays a dashboard fact rather than a push.
resource "grafana_rule_group" "app_latency" {
  name             = "app-latency"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Tripbot: database calls slow (p95 over 100 ms)"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "tripbot's Postgres p95 is {{ printf \"%.0f\" (index $values \"A\").Value }} ms over the last 5 min (normal is under 10)"
      link        = local.db_latency_panel_link
      description = "p95 of db_client_operation_duration_seconds across every operation has sat above 100 ms for 10 minutes. Normal prod is 1–8 ms per operation. Postgres lives on the data volume (nvme1n1, /var/mnt/data), so check that disk's flush latency and any host-storage alert first, then look for a lock pile-up or a missing index after a migration. If cnpg and cilium-operator restarted in lockstep, that is etcd stalling on the boot disk (nvme0n1) instead. Check the DB latency row on dashboard 12 for which operation moved, then the host-storage alerts and `kubectl -n prod-1-data get pods` for a cnpg restart."
    }
    labels = {
      severity = "warning"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "histogram_quantile(0.95, sum by (le) (rate(db_client_operation_duration_seconds_bucket{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m]))) * 1000"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [100] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "Tripbot: chat commands running past 10 s"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.command }} ran past 10 s {{ printf \"%.0f\" (index $values \"A\").Value }} times in the last 10 min"
      link        = local.command_latency_panel_link
      description = "Two or more runs of one command landed in the +Inf bucket of tripbot_command_duration_seconds within ten minutes — past 10 s, which no command is designed to take (!find's model hop is ~5 s, everything else well under 1 s). Prod sees about three lone stragglers a week, which this does not fire on. A cluster means the responder, the database or the gateway's chat send is hanging; the command row on dashboard 12 shows which."
    }
    labels = {
      severity = "warning"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (command) (increase(tripbot_command_duration_seconds_bucket{service_name=\"tripbot\", deployment_environment=\"prod-1\", le=\"+Inf\"}[10m])) - sum by (command) (increase(tripbot_command_duration_seconds_bucket{service_name=\"tripbot\", deployment_environment=\"prod-1\", le=\"10\"}[10m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [1.5] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "Tripbot: Postgres pool nearly full"
    for            = "2m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "tripbot-{{ $labels.service_platform }} is using {{ printf \"%.0f\" (index $values \"A\").Value }}% of its Postgres connections"
      link        = local.db_pool_dashboard_link
      description = "In-use connections have sat at 90% or more of the pool's bound (db_sql_connection_max_open) for 2 minutes. Past the bound a query waits for a free connection instead of opening one, so commands and the chat log slow down together. The usual causes are a burst of chat or arrivals, or slow queries holding connections (check the database-calls-slow rule and the host-storage alerts). A pool with no bound reports max_open 0 and this rule reads no data."
    }
    labels = {
      severity = "warning"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "100 * sum by (service_platform) (db_sql_connection_open{service_name=\"tripbot\", deployment_environment=\"prod-1\", status=\"inuse\"}) / (max by (service_platform) (db_sql_connection_max_open{service_name=\"tripbot\", deployment_environment=\"prod-1\"}) > 0)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [89.9] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name           = "Tripbot: queries waiting for a Postgres connection"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "tripbot-{{ $labels.service_platform }} queued {{ printf \"%.0f\" (index $values \"A\").Value }} queries behind a full pool in the last 5 min"
      link        = local.db_pool_dashboard_link
      description = "db_sql_connection_wait_total has been climbing for 5 minutes: queries are queuing because every pooled connection is in use. A lone wait during a burst is normal and does not fire this; a sustained one means the pool is too small for the load or something is holding connections. Dashboard 10 shows in-use against the bound and the time spent waiting."
    }
    labels = {
      severity = "warning"
      service  = "tripbot"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (service_platform) (increase(db_sql_connection_wait_total{service_name=\"tripbot\", deployment_environment=\"prod-1\"}[5m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

resource "grafana_rule_group" "console_access" {
  name             = "console-access"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Prod: console refused a Twitch login"
    for            = "0m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "A Twitch login the console doesn't admit knocked on prod: {{ $labels.reason }}"
      description = "console.audit logged `refused <method> <path>: {{ $labels.reason }}` on prod-1. A login that is waiting is a request for access — grant it a tier (or turn it away) from the console's settings page, and this resolves once the refusals stop. A login that isn't on the list is one the owner already denied coming back, which is worth a look rather than an action. The refusal that carries no login — a device behind the sidecar that hasn't logged in yet — is deliberately not matched here: a logged-out browser polls it hundreds of times a day."
    }
    labels = {
      severity = "warning"
      service  = "tripbot-console"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 600
        to   = 0
      }
      datasource_uid = data.grafana_data_source.loki.uid
      query_type     = "instant"
      model = jsonencode({
        refId         = "A"
        expr          = "sum by (reason) (count_over_time({namespace=\"prod-1\", container=\"tripbot-console\"} |= \"refused\" | json | logger=\"console.audit\" | pattern `<_>refused <_> <_>: <reason>\"<_>` | reason =~ \"twitch:.+\" [10m]))"
        queryType     = "instant"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // Plan staleness. Burrito plans every layer hourly, so an age past three
  // hours means a layer has missed three rounds — a controller that stopped
  // scheduling, not a slow plan. Measured 2026-09-09 the four layers sit at
  // 0.4-1.7h, so this has roughly 2x headroom over the normal cadence.
  //
  // This is the console's gauge, not Burrito's, and that is the point: it is
  // the one signal that still moves when Burrito itself is what died. The
  // label is `layer` (Burrito's own series use `layer_name` — they are
  // different families, don't unify them).
  //
  // no_data is Alerting, unlike everything else in this group: the series comes
  // from the console, so its disappearance means the console or Burrito is
  // down, which is precisely the outage. Pinned to prod-1 so a future stage
  // export cannot double-page.
  rule {
    name           = "Burrito: a layer's last plan has gone stale"
    for            = "15m"
    condition      = "C"
    no_data_state  = "Alerting"
    exec_err_state = "Error"

    annotations = {
      summary     = "Burrito has not completed a plan for {{ $labels.layer }} in over 3h"
      description = "console_terraform_plan_age_seconds for {{ $labels.layer }} has been above 3h for 15m — Burrito plans hourly, so that layer has missed at least three rounds and drift on it is now unreported. Nothing else in this group catches it: a layer that is never scheduled has nothing retrying and nothing erroring, and burrito_terraform_layer_status keeps serving the status of its last completed plan indefinitely. Check the burrito-controllers pods in the platform namespace, then the layer's Terraform resource for a stuck run. No data fires this rule too — the gauge comes from tripbot-console, so its absence means the console or the drift loop is down rather than that everything is fine."
    }
    labels = {
      severity = "warning"
      service  = "burrito"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (layer) (console_terraform_plan_age_seconds{deployment_environment=\"prod-1\"})"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [10800] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// Synthetic Monitoring. The checks themselves are in
// grafana-synthetic-monitoring.tf; this is what makes one of them page.
//
// Grouped on its own rather than folded into a service group because the
// signal is black-box: probe_success says a public endpoint answered wrong
// from outside the cluster, which is a different claim from any of the
// in-cluster rules above and points at Cloudflare or a binding rather than a
// pod.
resource "grafana_rule_group" "synthetic_health" {
  name             = "synthetic-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name = "guessr: the admin login is broken"
    for  = "10m"
    // no_data is OK: a check that stops reporting is the stopped-reporting
    // rule's to name, so this one fires only on an answer that came back wrong.
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "guessr.dana.lol/admin/ has stopped answering 401"
      description = "The guessr-admin probe expects 401 — the game refusing a request that carries no Twitch bearer token, which is the admin surface's resting state. Anything else means the gate moved: a 2xx is the admin surface answering a stranger, a 302 is Cloudflare Access back in front of it, and a 5xx is the Python Worker down or the Pages project's `API` service binding (set by hand in the dashboard — terraform cannot write deployment_configs) dropped, in which case the deleted JS Functions answer nothing. Read the answer with `curl -si https://guessr.dana.lol/admin/`; guessr's smoke.sh carries the same case block with the full reasoning."
    }
    labels = {
      severity = "warning"
      service  = "guessr"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 1800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // min_over_time rather than a bare instant read: the check runs every
        // ten minutes and Prometheus goes stale after five, so an instant
        // query reads no-data for half of every interval. The window latches a
        // single bad probe for 30m, which is the right shape for a
        // configuration value that does not flap.
        expr          = "min by (job) (min_over_time(probe_success{job=\"guessr-admin\"}[30m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  rule {
    name = "A public endpoint is failing its synthetic probes"
    for  = "5m"
    // Covers every check but guessr-admin and the channel-live checks, which
    // have their own rules: guessr-admin alerts on a specific status code, and
    // one platform off-air is the in-cluster stream rules' to name.
    // no_data is OK for the same reason as above.
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.job }} is failing its synthetic probes"
      description = "Grafana Synthetic Monitoring probes this endpoint from North Virginia, Oregon and London, and more than half of one region's probes in the last fifteen minutes came back failed. The checks and their body assertions are in terraform/platform/grafana-synthetic-monitoring.tf: `guessr` is the leaderboard API, which fails if either Pages or the D1 binding behind it is down; `dana-lol` and `whalecore` serve the same site from separate origins, DNS and certificates, so one failing alone is a DNS or certificate problem rather than an outage. A Pages deployment that publishes nothing still answers 200, which is why every check asserts on the body -- a rule firing while the site looks up means the body assertion is what failed."
    }
    labels = {
      severity = "warning"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 1800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // The fraction of a region's probes that succeeded, not the last one.
        // The slowest check runs every ten minutes against a five-minute
        // Prometheus staleness, so an instant read is no-data for half of
        // every interval; a fifteen-minute window always spans a probe.
        // Averaging rather than min_over_time keeps one failed probe from
        // latching the rule for the whole window, and taking the min across
        // jobs-by-region still catches the regional edge failure the three
        // probe locations exist to find.
        expr          = "min by (job) (avg_over_time(probe_success{job!~\"guessr-admin|.+-live\"}[15m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [0.5] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The outside view of "is anyone watching anything": the twitch-live and
  // youtube-live checks ask the platforms themselves, so this keeps working
  // when the minipc cannot reach Grafana Cloud and every in-cluster stream rule
  // reads no data.
  rule {
    name = "Every platform is off-air, seen from outside"
    for  = "5m"
    // no_data is OK: both checks silent is the stopped-reporting rule's to name.
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Neither Twitch nor YouTube shows the channel live"
      description = "No twitch-live or youtube-live probe has seen the channel live in the last ten minutes. These checks ask Twitch (the preview thumbnail answers 200 only while live) and YouTube (/live carries a watch-page canonical link only while live) from a Synthetic Monitoring probe in North Virginia, so they see what a viewer sees and do not depend on the minipc reaching Grafana Cloud. If the in-cluster OBS rules are quiet at the same time, suspect the minipc's network first: the 2026-10-15 outage looked exactly like this, with only the metrics-absent rules firing. Check `console --env prod doctor`, then the node. When every platform is parked on purpose, add a Grafana silence."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // Ten minutes spans two runs of the five-minute checks, so a single
        // failed probe on one platform never trips it and one live answer
        // anywhere in the window holds it off.
        expr          = "max(max_over_time(probe_success{job=~\".+-live\"}[10m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // The rule above needs every platform dark. One platform off-air while the
  // other streams is the in-cluster OBS rules' to catch, and they read no data
  // exactly when the minipc cannot reach Grafana Cloud, so each platform also
  // pages by itself here on a longer wait.
  rule {
    name = "A platform is off-air, seen from outside"
    for  = "15m"
    // no_data is OK: a silent check is the stopped-reporting rule's to name.
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.job }} has not seen the channel live for 15 minutes"
      description = "No {{ $labels.job }} probe has seen the channel live in the last ten minutes, and that has held for 15 minutes. The check asks the platform itself from a Synthetic Monitoring probe in North Virginia, so it sees what a viewer sees. If 'Every platform is off-air, seen from outside' is firing too, work that one: the house or its uplink is the likelier cause. If only this platform is dark, look at its own chain: `console --env prod doctor`, then that platform's OBS pod and stream key, then the platform's status page. When the platform is parked on purpose, add a Grafana silence."
    }
    labels = {
      severity = "critical"
      service  = "obs"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "max by (job) (max_over_time(probe_success{job=~\".+-live\"}[10m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }

  // A check that quietly stops checking reports green through an outage the
  // same way the paused UptimeRobot monitors did, so silence pages too, but
  // under its own name: on 2026-10-23 SM stopped scheduling guessr-admin while
  // the endpoint still answered 401, and the rule above it fired as "the admin
  // login is broken".
  rule {
    name           = "Synthetic Monitoring: a check has stopped reporting"
    for            = "10m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "the {{ $labels.job }} synthetic check has stopped reporting"
      description = "{{ $labels.job }} reported probe results in the last week and none in the last 30 minutes, so its endpoint is unwatched, not known broken. Curl the target from terraform/platform/grafana-synthetic-monitoring.tf to see whether the endpoint itself is fine. If it is and terraform shows no drift, SM has stopped scheduling the check: `-replace` the grafana_synthetic_monitoring_check, or toggle it off and on in the Synthetic Monitoring UI. Also rule out the free-tier execution quota (grafanacloud_org_sm_billable_check_executions on the usage datasource). A check deleted on purpose fires this for up to a week until its last result ages out of the window."
    }
    labels = {
      severity = "warning"
      service  = "monitoring"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 604800
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId = "A"
        // Jobs seen in the last week minus jobs seen in the last 30m. Thirty
        // minutes spans three runs of the slowest (ten-minute) check.
        expr          = "count by (job) (count_over_time(probe_success[7d])) unless count by (job) (count_over_time(probe_success[30m]))"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// The game's API: every /api/* request on guessr.dana.lol goes to the Python
// Worker adanalife-guessr-api through the Pages project's API service binding.
// An invocation that throws past the ASGI app, or dies over its CPU or memory
// limit, reaches the player as a bare 500 (`error code: 1101`) and the app as
// "Could not reach the scorer" -- and leaves no log line anywhere this stack
// reads. Cloudflare's invocation analytics count it, so this reads that count.
//
// The synthetic guessr check samples the leaderboard from three regions every
// five minutes and fires on more than half of one region failing, so an API
// failing a third of its requests can pass it for hours; this one counts every
// request.
//
// 5 errors in 15 minutes against the measured baseline (2026-09-29, the
// Worker's first day in production): 5 errors across 18:00-22:59 UTC, never
// more than 2 in an hour, against ~100-150 requests an hour. The incident that
// motivated the rule read 38 errors in 84 requests over 15 minutes.
resource "grafana_rule_group" "guessr_api" {
  name             = "guessr-api"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name      = "guessr: the API Worker is failing requests"
    for       = "5m"
    condition = "C"
    // No requests at all in the window is an empty list and no rows -- a quiet
    // night, not a failure. A token Cloudflare refuses is an HTTP 400, so a
    // broken credential surfaces through exec_err_state instead.
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "guessr's API Worker failed more than 5 requests in 15 minutes"
      description = "adanalife-guessr-api returned an error on more than 5 invocations in the last 15 minutes; its baseline is under 2 an hour. Players see this as a 500 with `error code: 1101` on scoring, the day's rounds and the leaderboards, and the iOS app as \"Could not reach the scorer\". The Worker's own record is Workers Logs in the Cloudflare dashboard (Workers & Pages → adanalife-guessr-api → Observability), where each failed invocation carries its outcome — `exceededResources` for the CPU or memory limit, `exception` with a stack trace for a throw. If it started at a deploy, roll the Worker back to its previous version (Workers & Pages → adanalife-guessr-api → Deployments). Leave the Pages project's `API` service binding in place: it is the only route to /api/ and /admin/, and removing it fails every one of those requests rather than handing them to a fallback."
    }
    labels = {
      severity = "critical"
      service  = "guessr"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 900
        to   = 0
      }
      datasource_uid = grafana_data_source.cloudflare_analytics.uid
      // Infinity's backend parser fills the $${__from}/$${__to} macros from the
      // rule's own time range, which is what makes the window 15 minutes. With
      // no dimensions the query sums the whole window into one row; with no
      // traffic it returns an empty list, which is no rows.
      model = jsonencode({
        refId  = "A"
        type   = "json"
        source = "url"
        format = "table"
        parser = "backend"
        url    = "/graphql"
        url_options = {
          method            = "POST"
          body_type         = "raw"
          body_content_type = "application/json"
          data = jsonencode({
            query = "{viewer{accounts(filter:{accountTag:\"${var.cloudflare_account_id}\"}){workersInvocationsAdaptive(limit:1,filter:{scriptName:\"adanalife-guessr-api\",datetime_geq:\"$${__from:date:iso}\",datetime_leq:\"$${__to:date:iso}\"}){sum{errors requests}}}}}"
          })
        }
        root_selector = "data.viewer.accounts.0.workersInvocationsAdaptive"
        columns       = [{ selector = "sum.errors", text = "errors", type = "number" }]
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [5] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// D1's free tier allows 5M rows read a day across the account, reset at 00:00
// UTC. Past it every read is refused until the reset, which takes guessr down:
// no rounds, no scoring, no boards. Cloudflare's own email arrives at 99%.
//
// Every five minutes rather than every one: the count moves slowly.
resource "grafana_rule_group" "cloudflare_quota" {
  name             = "cloudflare-quota"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = 300

  rule {
    name      = "Cloudflare: D1 rows read past 60% of the daily limit"
    for       = "5m"
    condition = "C"
    // Just after 00:00 UTC the new day has no reads yet, which is no rows. A
    // refused token is an HTTP 400 and surfaces through exec_err_state.
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "D1 has read over 3M of today's 5M free rows"
      description = "The account's D1 databases have read over 60% of the free tier's 5M rows a day. At 5M every read fails until 00:00 UTC and guessr is down with it. Find the query spending them, from api/ in the guessr repo: `npx wrangler d1 insights adanalife-guessr-answers --timePeriod=1d --sort-type=sum --sort-by=reads --limit=5`. A query reading far more rows than it returns wants an index or a cache; a high run count is a poller, such as a Grafana rule or an open console tab."
    }
    labels = {
      severity = "warning"
      service  = "guessr"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = grafana_data_source.cloudflare_analytics.uid
      // Filtered on the UTC date, not the rule's time range, so the sum starts
      // over when the limit does. With no dimensions it is one row across every
      // database, which is how the limit counts.
      model = jsonencode({
        refId  = "A"
        type   = "json"
        source = "url"
        format = "table"
        parser = "backend"
        url    = "/graphql"
        url_options = {
          method            = "POST"
          body_type         = "raw"
          body_content_type = "application/json"
          data = jsonencode({
            query = "{viewer{accounts(filter:{accountTag:\"${var.cloudflare_account_id}\"}){d1AnalyticsAdaptiveGroups(limit:1,filter:{date:\"$${__to:date:YYYY-MM-DD}\"}){sum{rowsRead}}}}}"
          })
        }
        root_selector = "data.viewer.accounts.0.d1AnalyticsAdaptiveGroups"
        columns       = [{ selector = "sum.rowsRead", text = "rows_read", type = "number" }]
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [3000000] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// The fleet's own radio (cdk8s/adanalife_k8s/constructs/radio.py). It is the
// stream's music bed and what the TV app and the console play, so a station off
// air is silent everywhere at once. tripbot's audio watchdog covers the stream
// with a local bed, which is why this is a warning and not critical: the stream
// keeps music, but the station itself needs a look.
//
// Two arms, either one fires:
//   - a station that has tracks yet is not on air (its mount is down while it
//     has something to play). A station with an empty library takes its mount
//     down on purpose, so liquidsoap_station_tracks > 0 keeps that quiet.
//   - the radio Deployment has no available pod. The liquidsoap_* series go stale
//     with the pod, so the station arm alone would read NoData; the readiness
//     probes on both Icecast and Liquidsoap's control port make this arm cover
//     a pod that runs without the console's control API, too.
//
// liquidsoap_station_{ready,tracks} are allowlisted into the cloud for this rule
// (k8s/monitoring/prod-1/values.yml). `for = 5m` rides out a Recreate rollout,
// which drops every station for under a minute.
resource "grafana_rule_group" "radio_health" {
  name             = "radio-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Radio: a station is off air"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Radio {{ $labels.station }}{{ $labels.deployment }} has been off air for 5m"
      description = "Either a station with tracks in its library has had no mount up for 5 minutes, or the radio Deployment in prod-1 has no available pod. The stream stays on music (tripbot's audio watchdog swaps to a local bed), but the TV app and the console's /radio page have nothing to play. Start with `kubectl --context admin@adanalife-minipc -n prod-1 get pod -l app=radio` and the liquidsoap container's logs. A pod that is Running but not Ready means Icecast or Liquidsoap's control port (8001) never came up. If the pod is healthy but the station is not, the station's source failed; check its library is on the node with `task k8s:prod:music-localize`. If prod-1-supporting is OutOfSync in Argo, the running radio is older than the merged config. The 15 — Radio dashboard shows each station's state, library and listeners."
    }
    labels = {
      severity = "warning"
      service  = "radio"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "((1 - max by (station) (liquidsoap_station_ready{namespace=\"prod-1\"})) and on (station) (max by (station) (liquidsoap_station_tracks{namespace=\"prod-1\"}) > 0)) or (max by (deployment) (kube_deployment_status_replicas_available{namespace=\"prod-1\", deployment=\"radio\"}) == bool 0)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// The in-cluster prober (cdk8s/adanalife_k8s/constructs/gatus.py). Gatus only
// evaluates; this is what makes a failing endpoint page. The inside view of what
// the synthetic-health group watches from outside: a data-plane service by its
// cluster DNS name, or a *.prod.whereisdana.today host through traefik with its
// cert more than 14 days from expiry.
//
// Two arms, either one fires:
//   - an endpoint in a paging group whose conditions have failed
//     (gatus_results_endpoint_success 0). The group list mirrors PAGING_GROUPS in
//     gatus.py (a cdk8s test holds them equal); upstream, public, nas, forum
//     and stage are on the dashboard for context and never page.
//   - the gatus Deployment has no available pod. The success series go stale with
//     the pod, so the endpoint arm alone would read NoData and stay quiet.
//
// gatus_results_endpoint_success is allowlisted into the cloud for this rule
// (k8s/monitoring/prod-1/values.yml). `for = 5m` is five failed 60s checks.
// The domains group checks hourly, so one refused WHOIS lookup would hold a 0
// for the hour; its arm reads the best result of the last 3h and fires only
// when three checks in a row failed.
resource "grafana_rule_group" "gatus_health" {
  name             = "gatus-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Gatus: an in-cluster endpoint is failing"
    for            = "5m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "Gatus: {{ $labels.group }}/{{ $labels.name }}{{ $labels.deployment }} failing"
      description = "Either a Gatus endpoint has failed its conditions for 5 minutes (a domain's hourly expiry check: three in a row), or the gatus Deployment has no available pod. The dashboard at https://gatus.prod.whereisdana.today (LAN or tailnet) shows which condition failed: [CONNECTED] for the data group (postgres, nats), [STATUS]/[BODY] for the apps, and [CERTIFICATE_EXPIRATION] > 336h on the lan-ingress hosts, where a cert under 14 days means cert-manager's renewal is stuck (`kubectl get certificate -A`); the dns group, where *.whereisdana.today no longer resolves to the minipc's LAN address (external-dns or Route53); and the domains group, where a registration under 30 days from expiry means auto-renew failed. Check the upstream group on the same dashboard before digging in: a red Twitch ingest, GHCR or internet check points away from the cluster. For the pod arm, start with `kubectl --context admin@adanalife-minipc -n gatus get pod`; the gatus Argo Application is synced by hand."
    }
    labels = {
      severity = "warning"
      service  = "gatus"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(1 - max by (group, name) (gatus_results_endpoint_success{namespace=\"gatus\", group=~\"data|apps|lan-ingress|dns\"})) or (1 - max by (group, name) (max_over_time(gatus_results_endpoint_success{namespace=\"gatus\", group=\"domains\"}[3h]))) or (max by (deployment) (kube_deployment_status_replicas_available{namespace=\"gatus\", deployment=\"gatus\"}) == bool 0)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "gt", params = [0] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}

// A prod stream component that was running and now has no available replica.
// The stream-health and relay-health rules are gated on the console's
// component-up metric, which reads 0 for a scaled-to-zero component, so they go
// quiet exactly when a sync or a stray scale takes a live platform's pod away.
// This rule reads kube-state-metrics directly. Running in the last 6h is what
// separates "just went away" from "parked": a platform that was never started
// never fires, and one left at zero stops paging after 6h. The console's stop
// button silences this rule for the deployment it stops (matching on the
// `service` label), so a deliberate stop doesn't page; keep the rule name in
// step with tripbot-console's alerts.SCALED_TO_ZERO_RULE.
// `for` is one evaluation: a rollout leaves a live Deployment at zero for at
// most one 60s scrape, so zero on two consecutive evaluations is not a rollout,
// and every further minute of `for` is a minute a dark stream goes unpaged.
resource "grafana_rule_group" "deploy_health" {
  name             = "deploy-health"
  folder_uid       = grafana_folder.tripbot.uid
  interval_seconds = local.alert_eval_interval_seconds

  rule {
    name           = "Prod: a running stream component has no pods"
    for            = "1m"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "Error"

    annotations = {
      summary     = "{{ $labels.deployment }} has no available pod in prod-1"
      description = "{{ $labels.deployment }} had a running pod within the last 6h and has had none for over a minute. The stream-health rules can't see this: they are gated on the console's component-up metric, which reads 0 for a scaled-to-zero component. If it wasn't stopped on purpose, `console --env prod scale {{ $labels.deployment }} start --yes` brings it back to its pre-stop replica count; then find what scaled it (the Deployment's managedFields name the manager and time)."
    }
    labels = {
      severity = "critical"
      service  = "{{ $labels.deployment }}"
    }

    data {
      ref_id = "A"
      relative_time_range {
        from = 300
        to   = 0
      }
      datasource_uid = data.grafana_data_source.prometheus.uid
      model = jsonencode({
        refId         = "A"
        expr          = "(max by (deployment) (kube_deployment_status_replicas_available{namespace=\"prod-1\", deployment=~\"(obs|playout|tripbot|onscreens|mediamtx|gateway)-(twitch|youtube|facebook|instagram|tiktok)\"}) == 0) and on (deployment) (max by (deployment) (max_over_time(kube_deployment_status_replicas_available{namespace=\"prod-1\", deployment=~\"(obs|playout|tripbot|onscreens|mediamtx|gateway)-(twitch|youtube|facebook|instagram|tiktok)\"}[6h])) > 0)"
        instant       = true
        intervalMs    = 60000
        maxDataPoints = 43200
      })
    }
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"
      relative_time_range {
        from = 0
        to   = 0
      }
      model = jsonencode({
        refId      = "C"
        type       = "threshold"
        expression = "A"
        conditions = [{
          type      = "query"
          evaluator = { type = "lt", params = [1] }
          operator  = { type = "and" }
          query     = { params = ["A"] }
          reducer   = { type = "last", params = [] }
        }]
      })
    }
  }
}
