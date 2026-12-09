# terraform/alerts.tf
#
# Grafana-native alerting for the site probes. See docs/adr/0001-grafana-native-
# alerting-for-site-probes.md for the decision and its boundary.
#
# WHY this lives in Grafana and not AWS: `probe_success` and
# `probe_ssl_earliest_cert_expiry` are produced by the on-prem Alloy's blackbox
# exporter and remote-written to Mimir. They exist NOWHERE in CloudWatch, so the
# AWS-native alerting posture from solidago ADR-0001 (ALB/ECS/RDS → CloudWatch →
# SNS) physically cannot see them. This file covers ONLY those probe-derived
# signals; it does not add any CloudWatch-sourced rules — that boundary stays
# intact.

# drosera is a PUBLIC repo — the recipient address is never committed. CI passes
# it as TF_VAR_alert_email (see terraform/README.md § CI). No default: a missing
# value fails the plan loudly rather than silently shipping alerts nowhere.
variable "alert_email" {
  type        = string
  sensitive   = true
  description = "Recipient for site-probe alert notifications. Set via TF_VAR_alert_email; never committed (public repo)."

  validation {
    condition     = length(trimspace(var.alert_email)) > 0
    error_message = "The TF_VAR_alert_email secret resolved to an empty string. GitHub Actions renders a MISSING repo secret as empty rather than failing, so 'no default' alone does not catch an unset secret — this check does."
  }
}

# First contact point on the stack (the live audit in #156 found zero). Routing
# is scoped per-rule via notification_settings below, so this does NOT touch the
# root notification policy tree.
resource "grafana_contact_point" "site_alerts_email" {
  name = "Site probe email"

  email {
    addresses = [var.alert_email]
  }
}

locals {
  # Per-site client model, mirroring the dashboards: adding a future site is a
  # one-line change here. Keep in sync with local.sites_dashboards in locals.tf.
  probe_alert_sites = [
    "pondviewlane.com",
    "essexcrossingatmontserrat.com",
    "lentago.dev",
    "icecreamtofightwith.com",
  ]

  # 21-day cert-expiry threshold (issue #156), expressed in seconds because the
  # query yields seconds-until-expiry (`probe_ssl_earliest_cert_expiry - time()`).
  cert_expiry_threshold_seconds = 21 * 24 * 60 * 60 # 1814400

  # Two rules per site, flattened so a single dynamic "rule" block emits them all.
  # The `job` label is exactly `integrations/blackbox/<domain>` — verified live,
  # do not guess a different shape.
  probe_alert_rules = flatten([
    for domain in local.probe_alert_sites : [
      {
        key       = "${domain}-down"
        domain    = domain
        name      = "Site down — ${domain}"
        expr      = "probe_success{job=\"integrations/blackbox/${domain}\"}"
        threshold = 1 # probe_success is 0 (down) or 1 (up); fire when < 1
        for       = "5m"
        summary   = "External probe for ${domain} has reported down (probe_success == 0) for 5m."
      },
      {
        key       = "${domain}-cert-expiry"
        domain    = domain
        name      = "TLS cert expiring — ${domain}"
        expr      = "probe_ssl_earliest_cert_expiry{job=\"integrations/blackbox/${domain}\"} - time()"
        threshold = local.cert_expiry_threshold_seconds
        for       = "1h" # slow-moving; 1h `for` only suppresses transient scrape gaps
        summary   = "TLS certificate for ${domain} expires in under 21 days."
      },
    ]
  ])
}

# One rule group holding every site-probe rule. A rule group's identity is
# `<folder_uid>:<name>`, so the 2026-07-24 folder flattening replaces this group
# rather than updating it — the rules are recreated identically and any in-flight
# alert state resets once. Expect that on the flattening apply only.
resource "grafana_rule_group" "site_probes" {
  name             = "Site probe alerts"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = { for r in local.probe_alert_rules : r.key => r }

    content {
      name      = rule.value.name
      condition = "C"
      for       = rule.value.for

      # LAN-vantage blind spot: the probes run from a single on-prem vantage point,
      # so an on-prem/WAN outage is indistinguishable from a site outage. We deliberately
      # do NOT suppress NoData — suppressing it (no_data_state = "OK") would mean a
      # real site outage during an on-prem outage produces NO alert at all. The failure
      # mode of this whole effort must be noise, never silence. See the ADR.
      # KeepLast on evaluation errors (#238): a transient Grafana Cloud query
      # failure holds the previous state instead of paging a DatasourceError
      # under this rule's severity. The "Loki ingest absence" group keeps
      # "Error" as the canary, so a sustained Cloud outage still notifies.
      no_data_state  = "NoData"
      exec_err_state = "KeepLast"

      # A: the raw probe value from Mimir (0/1 for probe_success, seconds-remaining
      # for the cert query). Kept unfiltered so "healthy" is a value, not an empty
      # result — filtering to empty in PromQL would masquerade as NoData when the
      # site is fine.
      data {
        ref_id         = "A"
        datasource_uid = "grafanacloud-prom"

        relative_time_range {
          from = 600
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          instant       = true
          range         = false
          editorMode    = "code"
          expr          = rule.value.expr
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "prometheus"
            uid  = "grafanacloud-prom"
          }
        })
      }

      # C: threshold on A. `lt threshold` fires site-down (value < 1) and
      # cert-expiry (seconds-remaining < 21d) with the same evaluator shape.
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId = "C"
          type  = "classic_conditions"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
          conditions = [{
            type = "query"
            evaluator = {
              type   = "lt"
              params = [rule.value.threshold]
            }
            operator = { type = "and" }
            query    = { params = ["A"] }
            reducer  = { type = "last", params = [] }
          }]
        })
      }

      # Per-rule routing — NOT the root notification policy. Keeping routing here
      # scopes it to these rules only; adopting grafana_notification_policy would
      # put the whole stack's routing under this repo (much larger blast radius).
      # repeat_interval throttles re-notification so an ongoing outage doesn't mail
      # every 60s evaluation cycle.
      notification_settings {
        contact_point   = grafana_contact_point.site_alerts_email.name
        repeat_interval = "4h"
      }

      labels = {
        service = "site-probe"
        domain  = rule.value.domain
      }

      annotations = {
        summary = rule.value.summary
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Ingest-absence alerts for the critical Loki streams (issue #150).
#
# WHY this is separate from the probe rules above: the failure class it catches
# is *silent ingest death*, not site downtime. Every silent failure this quarter
# was an ingest failure — a 3-day and a 9-day Loki outage (the 2026-07-10 incident
# report) and a 16-day Axiom outage (solidago#143), all of which stayed green on
# every existing safeguard. Nothing in the stack asked "is data still arriving?"
# These rules do exactly that: for each stream, count the lines over a cadence-
# appropriate window and alert when the count is zero OR the query returns no data.
#
# no_data_state = "Alerting" IS THE CRUX and is DELIBERATELY OPPOSITE to the probe
# rules above (which use "NoData"). For an absence alert, "no data" is not an
# ambiguous vantage-point failure — it is precisely the condition being watched
# for. A stopped stream produces an *empty* Loki result (a range-vector selector
# that matches no lines returns nothing, not a literal 0), so if NoData were
# suppressed or merely surfaced as NoData, these rules would stay silent through
# the very outage they exist to catch. The threshold on C (< 1) is the belt to
# no_data_state's suspenders for the rare case the query does return 0.
#
# SELECTOR CAVEAT: select on `log_source` ALONE. Streams may carry
# cluster="lentago-lab" (Fluent Bit / Alloy external_labels) while pre-2026-07-04
# data carries cluster="homelab"; adding a `cluster` matcher risks a selector that
# matches nothing and therefore never fires — the worst outcome for an absence rule.
locals {
  # Per-stream model, one entry per stream: adding a stream is a one-line change.
  # `window` is the count_over_time lookback (sized to each stream's cadence);
  # `from_seconds` is the rule's relative_time_range and must cover that window.
  #
  # firewalla_acl was originally treated as quiet and event-driven (and given a
  # wide 2h window) on the assumption that ACL alarms only emit on a matching
  # flow. Measurement says otherwise: 40,250 lines/2h on 2026-07-25 and 42,067
  # lines/2h on 2026-10-04 (~350/min) — continuous and high-volume, so the 2h
  # window is far wider than it needs to be (#176). It does NOT get zeek_dns/
  # zeek_conn's 30m, though: those are measured the same way but are per-packet
  # Zeek streams with inherently low burst variance, while firewalla_acl is
  # discrete alarm events and only 2h-bucket totals were measured here, not
  # minute-level gaps — a 30m window can't rule out a sub-window quiet stretch
  # the way the Zeek streams' measurement does. 1h matches the same
  # conservative class as zeek_http/zeek_files, which carry the same bucket-
  # only measurement caveat (#233 review). device_inventory needs no special
  # handling because its hourly cron IS a heartbeat — a known-cadence emitter
  # whose absence is unambiguous. Principle: constant-volume streams alert
  # directly; a heartbeat is the robust mechanism for genuinely quiet streams.
  #
  # 2026-08-09 (#183): the four betula#58 streams join the contract. Measured 24h
  # volumes (Loki instant query, 2026-08-09): zeek_ssl 150k, zeek_http 89k,
  # zeek_files 46k, zeek_weird 10k — all effectively continuous on this network,
  # so they alert with windows sized to volume. zeek_notice measured 161 lines/day,
  # sparse and bursty by nature (it emits only when the engine raises a notice), so
  # per the same principle as firewalla_acl-but-worse it gets NO absence alert — a
  # quiet day is a real zero, and the checker script still reports it missing if it
  # goes silent for a full 24h.
  loki_ingest_streams = [
    {
      key          = "device-inventory"
      stream       = "device_inventory"
      name         = "Ingest absence — device_inventory"
      window       = "3h"
      from_seconds = 10800
      summary      = "No device_inventory entries in the last 3h. This feed is betula's hourly Firewalla collector, pushing direct to Cloud Loki; a 3h gap means the publisher has missed ~2 runs and LAN name↔IP resolution is going stale."
    },
    {
      key          = "firewalla-acl"
      stream       = "firewalla_acl"
      name         = "Ingest absence — firewalla_acl"
      window       = "1h"
      from_seconds = 3600
      summary      = "No firewalla_acl log lines ingested in the last 1h. This is a high-volume stream (~350 lines/min; 42,067 lines/2h measured 2026-10-04, 40,250/2h on 2026-07-25), but only 2h-bucket totals are confirmed, not minute-level gaps, so it gets a conservative 1h window — a zero means the ACL alarm shipper has stopped delivering to Cloud Loki."
    },
    {
      key          = "zeek-conn"
      stream       = "zeek_conn"
      name         = "Ingest absence — zeek_conn"
      window       = "30m"
      from_seconds = 1800
      summary      = "No zeek_conn log lines ingested in the last 30m. This is a constant, high-volume stream — a zero means the Firewalla Fluent Bit conn shipper has stopped delivering to Cloud Loki."
    },
    {
      key          = "zeek-dns"
      stream       = "zeek_dns"
      name         = "Ingest absence — zeek_dns"
      window       = "30m"
      from_seconds = 1800
      summary      = "No zeek_dns log lines ingested in the last 30m. This is a constant, high-volume stream — a zero means the Firewalla Fluent Bit DNS shipper has stopped delivering to Cloud Loki."
    },
    {
      key          = "zeek-files"
      stream       = "zeek_files"
      name         = "Ingest absence — zeek_files"
      window       = "1h"
      from_seconds = 3600
      summary      = "No zeek_files log lines ingested in the last 1h. File-analysis records run ~46k lines/day; the 1h window absorbs quiet periods. A sustained gap means the files shipper has stopped."
    },
    {
      key          = "zeek-http"
      stream       = "zeek_http"
      name         = "Ingest absence — zeek_http"
      window       = "1h"
      from_seconds = 3600
      summary      = "No zeek_http log lines ingested in the last 1h. Plain-HTTP records run ~89k lines/day on this network; the 1h window absorbs browsing lulls. A sustained gap means the http shipper has stopped."
    },
    {
      key          = "zeek-ssl"
      stream       = "zeek_ssl"
      name         = "Ingest absence — zeek_ssl"
      window       = "30m"
      from_seconds = 1800
      summary      = "No zeek_ssl log lines ingested in the last 30m. TLS handshakes are a constant, high-volume stream (~150k lines/day) — a zero means the Firewalla Fluent Bit ssl shipper has stopped delivering to Cloud Loki."
    },
    {
      key          = "zeek-weird"
      stream       = "zeek_weird"
      name         = "Ingest absence — zeek_weird"
      window       = "2h"
      from_seconds = 7200
      summary      = "No zeek_weird log lines ingested in the last 2h. Protocol anomalies are steady low-volume background (~10k lines/day); a 2h zero is implausible on a live network and means the weird shipper has stopped."
    },
    {
      # The liveness signal for betula's GitHub collector (LXC 105): one line
      # per repo every 5 min, even when nothing changed. The Change pipeline
      # and CI runners groups both read that collector with no_data = OK, so
      # without this rule a dead collector silences them instead of paging
      # (#292). 1h, because a GitHub rate-limit backoff can legitimately skip
      # ticks until the hourly reset.
      key          = "github-branch-head"
      stream       = "github_branch_head"
      name         = "Ingest absence — github_branch_head"
      window       = "1h"
      from_seconds = 3600
      summary      = "No github_branch_head lines in the last 1h. betula's GitHub collector on LXC 105 pushes one per repo every 5 min; a 1h gap means it has stopped (check betula-github.timer and its journal), and the Change pipeline and CI runners alerts are blind until it is back."
    },
  ]
}

# One rule group for the four on-prem-source feeds (Zeek/ACL from the Firewalla,
# device_inventory from the on-prem Alloy). This group was already in the folder that
# the 2026-07-24 flattening renamed to "Lentago", so the reference change below is
# uid-identical and the group is updated in place, not replaced.
resource "grafana_rule_group" "loki_ingest_absence" {
  name             = "Loki ingest absence"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  dynamic "rule" {
    # The list, in order, not a map keyed by r.key: rules in a group are
    # positional, and a map iterates in key order, so a new key that sorts
    # mid-list rewrote every later rule under its neighbour's uid (#292).
    # Append new streams at the end of loki_ingest_streams.
    for_each = local.loki_ingest_streams

    content {
      name = rule.value.name
      # 10m persistence guard so a single transient empty result / Loki hiccup
      # does not page; negligible next to each stream's window.
      for = "10m"

      # See the block comment above: "no data" is the alerting condition here,
      # NOT an ambiguous vantage-point failure. Getting this backwards produces
      # rules that stay silent through the outage they exist to catch.
      # exec_err_state stays "Error" here, unlike the KeepLast paging groups
      # (#238): this group is the canary that still notifies when Cloud
      # queries fail outright.
      condition      = "C"
      no_data_state  = "Alerting"
      exec_err_state = "Error"

      # A: sum(count_over_time({log_source="X"}[window])) against Cloud Loki.
      # The Loki datasource UID is hardcoded exactly as the probe rules hardcode
      # grafanacloud-prom — the datasource_uid_rewrites machinery in locals.tf
      # rewrites dashboard JSON only, never alert rules.
      data {
        ref_id         = "A"
        datasource_uid = "grafanacloud-logs"
        query_type     = "instant"
        # query_type must mirror the model's queryType: the alerting API lifts
        # it onto the query, and an unset value plans `"instant" -> null` on
        # every apply (#221).

        relative_time_range {
          from = rule.value.from_seconds
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          expr          = "sum(count_over_time({log_source=\"${rule.value.stream}\"}[${rule.value.window}]))"
          queryType     = "instant"
          editorMode    = "code"
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "loki"
            uid  = "grafanacloud-logs"
          }
        })
      }

      # C: fire when the reduced value of A is < 1 (i.e. exactly 0). The empty-
      # result / stream-gone case never reaches this evaluator — it surfaces as
      # NoData and is handled by no_data_state = "Alerting" above.
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId = "C"
          type  = "classic_conditions"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
          conditions = [{
            type = "query"
            evaluator = {
              type   = "lt"
              params = [1]
            }
            operator = { type = "and" }
            query    = { params = ["A"] }
            reducer  = { type = "last", params = [] }
          }]
        })
      }

      # Reuse the single existing contact point (issue #150 says do not add a
      # second). Per-rule routing only — NOT the root notification policy.
      # repeat_interval throttles re-notification so a deliberate quiet period
      # (e.g. Firewalla maintenance) does not mail every evaluation cycle.
      notification_settings {
        contact_point   = grafana_contact_point.site_alerts_email.name
        repeat_interval = "4h"
      }

      labels = {
        service = "loki-ingest"
        stream  = rule.value.stream
      }

      annotations = {
        summary = rule.value.summary
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Site availability SLOs + multi-window, multi-burn-rate alerts (issue #195).
# See docs/adr/0008-site-availability-slos-and-burn-rate-alerts.md.
#
# WHY this is a distinct group from "Site probe alerts" above: those rules are
# SYMPTOM alerts — "probe_success == 0 right now" — which page on every blip,
# including a 30-second on-prem-WAN hiccup that consumes a trivial slice of the
# month's budget. These rules are OBJECTIVE alerts: they page only when the
# rate of failure is fast enough to threaten the monthly error budget, and
# ticket when slow erosion is eating it. The symptom rules answer "is it down?";
# these answer "do we need to care?" Both are kept — a hard-down still pages via
# the group above; this group adds budget-aware routing on top.
#
# THE SLO. 99.9% availability, measured as the fraction of successful outside-in
# blackbox probes over a rolling 30-day window. 99.9% is the honest target for a
# free-tier, on-prem-fronted estate: the probe path crosses a residential WAN, a
# Proxmox LXC, and Grafana Cloud's free tier, none of which carry a four-nines
# guarantee — claiming 99.99% (52 min/YEAR) would be theatre when a single
# 5-minute home-internet blip already blows a year of that budget. 99.9% over
# 30 days = 43.2 minutes of allowed downtime per window, which is defensible:
# achievable on this infrastructure yet tight enough that a real regression
# shows up as budget burn rather than noise. The 30-day window matches the
# Google SRE Workbook's canonical burn-rate table (from which the 14.4 / 3
# multipliers below are derived) so the numbers are directly comparable to the
# published reference rather than re-derived for a bespoke window.
#
# NO NEW SERIES. Burn rate is computed inline with avg_over_time() at
# evaluation time — there are no recording rules, so this adds ZERO active
# series to Mimir (the stack runs ~9k of the 15k free-tier cap). Grafana-managed
# alert rules evaluate in Grafana's engine and are not remote-written back to
# Mimir either. See the PR body for the series-impact note.
#
# no_data_state = "NoData", identical to the "Site probe alerts" group and for
# the same LAN-vantage reason: a single-vantage probe can't tell a real outage
# from an on-prem/WAN outage, so suppressing NoData (→ "OK") would silence a genuine
# site outage that coincides with an on-prem outage. The failure mode stays noise,
# never silence.
locals {
  # 1 - target, hardcoded (not `1 - 0.999`) to keep the generated PromQL a clean
  # `/ 0.001` rather than a float-noisy `/ 0.0009999999999999998`. Burn rate is
  # then (failed-probe fraction over the window) / 0.001, so a burn rate of 1
  # exhausts the whole 30-day budget in exactly 30 days, 14.4 in ~50 hours.
  slo_error_budget_fraction = 0.001

  # THREE PUBLIC SITES ONLY (issue #195). essexcrossingatmontserrat.com is
  # deliberately excluded even though it has a probe: it shares pondviewlane's
  # ECS service (different domain_name, one service — see locals.tf), so its
  # availability is not an independent objective. The claytonia queue SLO is
  # tracked separately in issue #200 and is explicitly out of scope here.
  slo_sites = [
    "lentago.dev",
    "icecreamtofightwith.com",
    "pondviewlane.com",
  ]

  # SPOT-BACKED SITES (issue #320, ADR-0008 amendment 2026-11-05). lentago.dev
  # and pondviewlane.com run one Fargate Spot task each, so a routine Spot
  # interruption is a one-to-few-minute single-task gap. Their fast-burn page
  # waits `for = 10m` instead of 2m: the 5m short window stays above threshold
  # for the gap plus ~5m, so 10m rides through a gap of up to ~5m (the symptom
  # alert's own `for 5m`) while a sustained outage still pages. The symptom
  # alert and the slow-burn ticket are unchanged; other sites keep 2m.
  slo_spot_sites = [
    "lentago.dev",
    "pondviewlane.com",
  ]

  # Multi-window, multi-burn-rate pair per site (Google SRE Workbook, "Alerting
  # on SLOs" § multiwindow, multi-burn-rate alerts). Each alert combines a LONG
  # window (the burn-rate condition) AND a SHORT window (confirms the burn is
  # STILL happening) — both must exceed the threshold to fire. The short window
  # is what gives fast reset: without it, an alert triggered by the long window
  # stays lit for the whole long window after the incident ends. Fewer, better
  # alerts is the whole point, so we ship exactly two tiers, not the workbook's
  # full four:
  #
  #   fast burn (PAGE):   14.4x over 1h, confirmed over 5m  → burns 2% of the
  #                       30-day budget in the 1h window. Page-worthy: at this
  #                       rate the entire month's budget is gone in ~50h.
  #   slow burn (TICKET):  3x over 24h, confirmed over 2h   → burns 10% of the
  #                       budget over the 24h window. Ticket-worthy: slow
  #                       erosion, not an emergency, but it will exhaust the
  #                       budget this month if left unattended.
  #
  # Thresholds are `gt` on the burn rate (unlike the site-down rules' `lt` on
  # the raw probe value). Windows are capped at 24h — a 3-day avg_over_time is a
  # heavy Mimir range query for a marginal gain, and 3x/24h is the workbook's
  # own alternative ticket tier, so nothing is lost.
  slo_burn_alerts = flatten([
    for domain in local.slo_sites : [
      {
        key             = "${domain}-fast-burn"
        domain          = domain
        name            = "SLO fast burn (page) — ${domain}"
        long_window     = "1h"
        short_window    = "5m"
        long_seconds    = 3600
        burn_threshold  = 14.4
        for             = contains(local.slo_spot_sites, domain) ? "10m" : "2m" # 2m: brief persistence guard (the 5m short window suppresses single-scrape blips); 10m on Spot-backed sites rides through a short single-task gap (#320)
        severity        = "critical"
        repeat_interval = "1h"
        # Runbook line: exhausting the budget at this rate empties the whole
        # 30-day allowance in ~50h. Confirm a real outage (not an on-prem/WAN blip)
        # via the site dashboard's probe panels, then treat as a live incident.
        summary = "Fast SLO burn on ${domain}: failed-probe rate is >14.4x the 99.9%/30d budget over both 1h and 5m. At this rate the full monthly error budget (43.2 min) is gone in ~50h — respond now. Runbook: check the site dashboard (/d/site-${replace(domain, ".", "-")}) to rule out an on-prem/WAN-only outage, then escalate as a live incident."
      },
      {
        key             = "${domain}-slow-burn"
        domain          = domain
        name            = "SLO slow burn (ticket) — ${domain}"
        long_window     = "24h"
        short_window    = "2h"
        long_seconds    = 86400
        burn_threshold  = 3
        for             = "15m" # slow signal; a longer guard avoids ticketing on a transient 2h bump
        severity        = "warning"
        repeat_interval = "12h"
        # Runbook line: not an emergency, but the budget is eroding faster than
        # the month can absorb. Open a ticket and investigate the recurring
        # failures during business hours.
        summary = "Slow SLO burn on ${domain}: failed-probe rate is >3x the 99.9%/30d budget over both 24h and 2h — ~10% of the monthly error budget consumed in a day. Not paging, but the budget will exhaust this month if unaddressed. Runbook: open a ticket, review the site dashboard (/d/site-${replace(domain, ".", "-")}) burn-rate panel for the failure pattern."
      },
    ]
  ])
}

# One rule group for the six SLO burn-rate rules (2 per site x 3 sites). Same
# folder and per-rule routing model as the three groups above.
resource "grafana_rule_group" "site_slo_burn" {
  name             = "Site SLO burn rate"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = { for r in local.slo_burn_alerts : r.key => r }

    content {
      name = rule.value.name
      for  = rule.value.for

      # KeepLast on evaluation errors (#238): a transient Grafana Cloud query
      # failure holds the previous state instead of paging a DatasourceError
      # under this rule's severity. The "Loki ingest absence" group keeps
      # "Error" as the canary, so a sustained Cloud outage still notifies.
      condition      = "C"
      no_data_state  = "NoData" # see block comment: single-vantage probe, keep failure mode = noise
      exec_err_state = "KeepLast"

      # A: burn rate over the LONG window. Burn rate = (1 - availability) / budget
      # fraction, where availability = avg_over_time(probe_success[w]) (the 0/1
      # gauge averaged over the window). Kept as a real value (not filtered to
      # empty) so "healthy" reads as ~0, not NoData.
      data {
        ref_id         = "A"
        datasource_uid = "grafanacloud-prom"

        relative_time_range {
          from = rule.value.long_seconds
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          instant       = true
          range         = false
          editorMode    = "code"
          expr          = "(1 - avg_over_time(probe_success{job=\"integrations/blackbox/${rule.value.domain}\"}[${rule.value.long_window}])) / ${local.slo_error_budget_fraction}"
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "prometheus"
            uid  = "grafanacloud-prom"
          }
        })
      }

      # B: burn rate over the SHORT window — the "still happening" confirmation
      # that gives the alert a fast reset once the incident clears.
      data {
        ref_id         = "B"
        datasource_uid = "grafanacloud-prom"

        relative_time_range {
          from = rule.value.long_seconds
          to   = 0
        }

        model = jsonencode({
          refId         = "B"
          instant       = true
          range         = false
          editorMode    = "code"
          expr          = "(1 - avg_over_time(probe_success{job=\"integrations/blackbox/${rule.value.domain}\"}[${rule.value.short_window}])) / ${local.slo_error_budget_fraction}"
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "prometheus"
            uid  = "grafanacloud-prom"
          }
        })
      }

      # C: fire only when BOTH windows exceed the burn threshold. Two classic
      # conditions AND-ed together IS the multi-window mechanism — the long
      # window sets sensitivity, the short window forces a fast reset.
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId = "C"
          type  = "classic_conditions"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
          conditions = [
            {
              type = "query"
              evaluator = {
                type   = "gt"
                params = [rule.value.burn_threshold]
              }
              operator = { type = "and" }
              query    = { params = ["A"] }
              reducer  = { type = "last", params = [] }
            },
            {
              type = "query"
              evaluator = {
                type   = "gt"
                params = [rule.value.burn_threshold]
              }
              operator = { type = "and" }
              query    = { params = ["B"] }
              reducer  = { type = "last", params = [] }
            },
          ]
        })
      }

      # Reuse the single existing contact point — same as every other group in
      # this file. Per-rule routing only, so the root notification policy tree
      # stays untouched. Page tier re-notifies hourly, ticket tier every 12h.
      notification_settings {
        contact_point   = grafana_contact_point.site_alerts_email.name
        repeat_interval = rule.value.repeat_interval
      }

      labels = {
        service  = "site-slo"
        domain   = rule.value.domain
        severity = rule.value.severity
      }

      annotations = {
        summary = rule.value.summary
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Bullpen (claytonia runner fleet) liveness + retry alerts (issue #207).
# See docs/adr/0009-bullpen-liveness-and-retry-alerting.md.
#
# WHY: game-day #1 (2026-08-17, lentago/.github fleet-reports/incidents/
# 2026-08-17-gameday-1-runner-kill.md) killed claude-runner-5 mid-job. The
# queue's stale-heartbeat reaper requeued the orphan (`.retry`) and a second
# worker finished it in 84s — fully autonomous recovery — and NO ALERT FIRED
# ANYWHERE, because nothing watches worker liveness or requeue events. The
# archive then volunteered two more real production reaps (2026-07-08) that
# also went unnoticed. This is the third "absence of expected signal" member
# in the family with #176 (Loki ingest absence) and #204 (red main-branch
# runs): silent self-healing hides real infrastructure problems (a host that
# reboots its workers nightly would look like nothing at all).
#
# BOUNDARY (from the issue): the alert rules belong HERE — drosera owns the
# observability pane. claytonia owns emitting any telemetry these rules need
# but that Loki does not yet carry. That boundary is load-bearing for the
# caveat below.
#
# SIGNAL — same one the Claytonia — Runner Fleet dashboard already renders.
# The dashboard's "Offload — concurrent runs" panel counts distinct workers
# from the `event="job_running"` heartbeat on `{job="claude_runner"}`
# (dashboards/claytonia-runner-fleet.json). That heartbeat is pushed every
# ~15s WHILE A WORKER IS PROCESSING A JOB. These rules build the headcount on
# the identical inner expression, aggregated to a scalar.
#
# LIMITATION — READ BEFORE TUNING. job_running marks BUSY workers, not
# idle-but-alive ones (the panel description says so verbatim: "distinct busy
# workers"). There is no always-on runner-fleet liveness heartbeat in Loki
# today: `session_running` is the workstation (`claude_local`) heartbeat, and
# the queue's own `workers/<host>.alive` 30s heartbeat is a git-queue FILE,
# not shipped to Loki. Consequence: on a genuinely low-load or idle stretch,
# fewer than 5 (or zero) workers will have run a job in the window and the
# headcount rules WILL fire even though every worker is healthy. The durable
# fix is claytonia shipping `workers/<host>.alive` to Loki as an always-on
# heartbeat (the boundary above) — at which point rule 1/3's query flips to
# that stream and the busy/alive ambiguity disappears. Until then these two
# rules trade some idle-period noise for closing the game-day gap; the retry
# rule (rule 2) has no such caveat and is the sharpest of the three. See the
# PR body — this whole group is marked needs-live-verify (no Loki creds in the
# authoring env, so the queries below are unproven against live data).
#
# NO NEW SERIES (15k Mimir cap): these are Loki-datasource rules evaluated in
# Grafana's engine — zero remote-written series, same as the ingest-absence
# group (the context-ledger group, which also lived here, was retired 2026-09-21).
locals {
  # ── HELD: worker-headcount rules (below-strength ticket + fully-dark page) ──
  # Live verification (2026-08-17, reviewer) confirmed the PR's own caveat is
  # disqualifying: `event="job_running"` marks BUSY workers, not alive ones.
  # Over a 3h window the headcount correctly returned 5, but over the rules'
  # 15m window an idle-but-healthy fleet reads as 1 (or 0) — the below-strength
  # ticket would fire on every quiet stretch and the fully-dark rule would PAGE
  # nightly (no_data_state = Alerting on an empty result). Held until claytonia
  # ships the queue's existing 30s `workers/<host>.alive` heartbeat into the
  # {job="claude_runner"} stream (claytonia#110); then both rules land with the
  # alive selector and none of this ambiguity:
  #   bullpen_expected_workers  = 5
  #   count(max by (worker) (count_over_time({job="claude_runner"} | json | event="worker_alive" [5m]) > bool 0))
  # The retry rule below has no busy-vs-alive dependency and ships now.


  bullpen_rules = [
    {
      key  = "retry-requeue"
      name = "Bullpen job requeued (.retry)"
      # Rule 2 — the sharpest of the three, no busy-vs-alive caveat. The stale-
      # heartbeat reaper requeues an orphaned job with a `.retry` runid suffix
      # (game-day post-mortem: the reap leaves `logs/<runid>.retry.*` artifacts;
      # `runid` is the same field the dashboard's "Recent runner jobs" panel
      # renders). Every firing is a worker death worth a ticket — at-least-once
      # recovery working as designed, but silent, which is the whole finding.
      # Presence check over 1h so a single requeue is caught; `for = "0s"` fires
      # immediately (a requeue is a discrete event, not a trend); no_data_state
      # = "OK" because "no retries" is the overwhelmingly normal case (same
      # stance as the other presence checks in this file).
      #
      # ASSUMPTION the reviewer MUST live-verify: that the requeued run's `.retry`
      # marker appears in Loki as a `runid` matching /.+\.retry/. If claytonia
      # instead carries retry state in a different field (e.g. an `attempt`
      # count or a `retry=true` flag), swap the selector — the rule shape is
      # unchanged. Confirmed telemetry emission is claytonia's boundary.
      expr            = "sum(count_over_time({job=\"claude_runner\"} | json | runid =~ \".+\\\\.retry\" [1h]))"
      from_seconds    = 3600
      evaluator_type  = "gt"
      threshold       = 0
      for             = "0s"
      no_data_state   = "OK"
      severity        = "warning"
      repeat_interval = "6h"
      summary         = "A bullpen job was requeued as .retry in the last hour — the stale-heartbeat reaper reclaimed an orphaned job, i.e. a worker died mid-job and recovery self-healed silently. Not urgent (at-least-once recovery worked), but every firing is a real worker death worth investigating: check which runner dropped out on the Claytonia — Runner Fleet dashboard and why (OOM, host reboot, pct stop)."
    },
  ]
}

# One rule group for the three bullpen rules. Same folder, contact point, and
# per-rule routing model as the four groups above. The A+C single-condition
# shape (per-rule evaluator_type / threshold / no_data_state) is the template
# the later groups in this file reuse; it originated with the context-ledger
# group, retired 2026-09-21.
resource "grafana_rule_group" "bullpen_liveness" {
  name             = "Bullpen liveness"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = { for r in local.bullpen_rules : r.key => r }

    content {
      # KeepLast on evaluation errors (#238): a transient Grafana Cloud query
      # failure holds the previous state instead of paging a DatasourceError
      # under this rule's severity. The "Loki ingest absence" group keeps
      # "Error" as the canary, so a sustained Cloud outage still notifies.
      name           = rule.value.name
      for            = rule.value.for
      condition      = "C"
      no_data_state  = rule.value.no_data_state
      exec_err_state = "KeepLast"

      # A: the Loki query — either the distinct-active-worker headcount (rules 1
      # and 3 share local.bullpen_active_workers_expr) or the .retry presence
      # count (rule 2). Loki datasource UID hardcoded exactly as the other
      # Loki-sourced groups (grafanacloud-logs); the locals.tf datasource
      # rewrite machinery touches dashboard JSON only, never alert rules.
      data {
        ref_id         = "A"
        datasource_uid = "grafanacloud-logs"
        query_type     = "instant"
        # query_type must mirror the model's queryType: the alerting API lifts
        # it onto the query, and an unset value plans `"instant" -> null` on
        # every apply (#221).

        relative_time_range {
          from = rule.value.from_seconds
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          expr          = rule.value.expr
          queryType     = "instant"
          editorMode    = "code"
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "loki"
            uid  = "grafanacloud-logs"
          }
        })
      }

      # C: threshold on A. evaluator_type varies per rule (lt for the two
      # headcount rules, gt for the retry presence check) — same per-rule
      # comparator pattern as the other dynamic groups in this file.
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId = "C"
          type  = "classic_conditions"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
          conditions = [{
            type = "query"
            evaluator = {
              type   = rule.value.evaluator_type
              params = [rule.value.threshold]
            }
            operator = { type = "and" }
            query    = { params = ["A"] }
            reducer  = { type = "last", params = [] }
          }]
        })
      }

      # Reuse the stack's single contact point — every group in this file does.
      # Per-rule routing only; the root notification policy stays untouched.
      # Page tier re-notifies hourly, tickets every 6–12h.
      notification_settings {
        contact_point   = grafana_contact_point.site_alerts_email.name
        repeat_interval = rule.value.repeat_interval
      }

      labels = {
        service  = "bullpen"
        severity = rule.value.severity
      }

      annotations = {
        summary = rule.value.summary
      }
    }
  }
}

# ---------------------------------------------------------------------------
# On-prem availability alerts (issue: 2026-08-29 pve3 outage post-mortem).
#
# WHY: on 2026-08-29 18:55 EDT pve3's onboard Intel I219-V NIC hit an e1000e TX
# unit hang. The PHY link stayed UP while transmit died, so the host was
# islanded for 17 HOURS, taking Home Assistant (VM 100 / HAOS, USB-pinned to
# pve3 and unable to migrate) off the LAN with it — and nobody was paged. This
# was NOT a monitoring gap: probe_success{job="integrations/blackbox/
# homeassistant-http"} sat at 0 continuously from 2026-08-29T23:00Z to
# 2026-08-30T16:00Z. It was an ALERTING gap — before this group, every rule in
# this file covered the public sites, Loki ingest, context-ledger, or the
# bullpen, and NOTHING watched on-prem host or Home Assistant availability. These
# rules close that gap; rule (a) alone would have caught the outage in 5 minutes.
#
# TWO INDEPENDENT VANTAGES, DELIBERATELY (rules b and c are belt-and-braces):
#   (b) outside-in ICMP pull — the LXC 105 blackbox prober pings the host; the
#       series dies when the host/NIC/LAN path between prober and host is down.
#   (c) inside-out metrics push — the host's own Alloy scrapes localhost:9100
#       and remote_writes `up`; the series dies when the host's Alloy stops,
#       even if ICMP still answers.
# They fail INDEPENDENTLY: a NIC TX hang (this outage) kills both, but a hung
# Alloy agent kills only (c), and a prober/LXC-105 fault kills only (b). Keeping
# both means a single-path failure still surfaces exactly which path broke.
#
# THE absent_over_time() CRUX (rule c) — do NOT "simplify" this to `up == 0`.
# node_exporter here is host-local PUSH: every host runs its own Alloy that
# scrapes localhost and remote_writes to Mimir (README § "central pull vs.
# host-local push"). When a host dies or is islanded, its `up` series goes
# ABSENT — it never reports 0, because the thing that would emit the 0 is the
# very agent that died. Verified against the real outage window:
# up{job="node",instance="pve3"} simply STOPS at 2026-08-29T23:00Z and resumes
# at 2026-08-30T16:30Z, with no zero samples in between. An `up == 0` rule would
# NEVER have fired. absent_over_time(up[10m]) returns 1 exactly when the series
# has been missing for the whole window, which is the condition we need.
#
# no_data_state VARIES per rule kind — re-derived from each query's shape, not
# copied:
#   * rules (a)/(b) query the raw probe_success gauge (0 down / 1 up) and fire on
#     `lt 1`. NoData means the single-vantage probe returned nothing, an
#     ambiguous on-prem/WAN-vs-target failure — so no_data_state = "NoData", exactly
#     as the "Site probe alerts" group above, keeping the failure mode noise not
#     silence.
#   * rule (c) uses absent_over_time, which returns EMPTY (→ NoData) precisely
#     when the host is HEALTHY (the `up` series is present, so it is not absent).
#     Here NoData is the normal, good case, so no_data_state = "OK" — the exact
#     opposite of the Loki-ingest-absence group, and getting it backwards would
#     make every healthy host page constantly.
locals {
  # Rule (b) — outside-in ICMP reachability. Every host here has a blackbox ICMP
  # target in alloy/config.alloy, so its metrics carry job="integrations/
  # blackbox/<host>" (verified live label shape). severity: pve3 is CRITICAL
  # because it is the single point of failure — HAOS (VM 100) is USB-pinned to it
  # and cannot migrate, so pve3 down = Home Assistant down (this outage). neptune
  # (the NAS) is CRITICAL too; the rest are warning. The address is carried only
  # to put a concrete "ping this IP" first step in the summary.
  onprem_reachability_hosts = [
    { host = "pve3", address = "192.168.139.55", severity = "critical" },
    { host = "pve4", address = "192.168.139.210", severity = "warning" },
    { host = "pve5", address = "192.168.139.230", severity = "warning" },
    { host = "neptune", address = "192.168.139.6", severity = "critical" },
    { host = "firewalla", address = "192.168.139.1", severity = "warning" },
  ]

  # Rule (c) — inside-out node_exporter push. ONLY the four hosts that run a
  # host-local Alloy (neptune + the three Proxmox nodes) emit up{job="node",
  # instance=<host>}; firewalla and ap-office run no Alloy and so are absent here
  # by design — an absent_over_time rule on a series that never exists would fire
  # forever.
  onprem_node_hosts = ["pve3", "pve4", "pve5", "neptune"]

  # Storage rules (2026-10-25 guest storage audit): every guest disk sits on
  # its node's single-SSD lvmthin pool, overprovisioned 123% (pve4) and 157%
  # (pve5), and a full pool takes every guest on the node down at once.
  # lvm_thin_pool_* come from the textfile collector that
  # scripts/deploy-node-exporter.sh installs; kalmia's pve_host role sets
  # autoextend at 80%, so data above 85% for 15m means autoextend failed or the
  # VG is spent. Root fs covers `local`, which once held a VM disk.
  onprem_pve_hosts = ["pve3", "pve4", "pve5"]

  # Cluster quorum rules (#356, part of lentago/kalmia#445). Since 2026-12-09
  # homelab-cluster is pve3/pve4/pve5 (1 vote each) plus a corosync QDevice on
  # neptune (corosync-qnetd, LMS, 2 votes): 5 expected, quorum 3. With the
  # QDevice voting, any two nodes can fail; without it the cluster stays
  # quorate on 3 of 5 but cannot lose a single node, and nothing else shows it.
  # corosync_* come from the corosync-quorum-textfile collector that
  # scripts/deploy-node-exporter.sh installs on every node with corosync. Each
  # node reports its own view, so the value rules take min() across the nodes:
  # any one node without the QDevice vote, or without quorum, is the failure.
  #
  # Push metrics go absent, not 0, so the value rules use no_data_state = "OK"
  # and a per-node "Quorum metrics silent" rule catches the collector going
  # quiet. That rule is ANDed with present_over_time(up) so it stays quiet when
  # the whole host is gone ("Host metrics silent" owns that case), and it also
  # fires when the file is older than 10m: node_exporter keeps serving a stale
  # textfile forever if the timer stops. Either branch needs ~10m to become true
  # and then holds for `for = 10m`, so a stopped collector pages after ~20m.
  #
  # The keys start with "votequorum-" so they sort after every existing key:
  # the group below iterates a map, i.e. in key order, and rules in a group are
  # positional, so a key sorting mid-list would rewrite each later rule under
  # its neighbour's uid (see the "Loki ingest absence" group, #292).
  corosync_qdevice_expected_votes = 2 # LMS on 3 nodes: N-1. Change with the cluster size.
  corosync_nodes_re               = join("|", local.onprem_pve_hosts)

  # All three rule kinds share one flat schema (key/name/expr/from_seconds/
  # evaluator_type/threshold/for/no_data_state/severity/repeat_interval/summary)
  # so a single dynamic "rule" block fans them all out, exactly as the
  # bullpen group above does.
  onprem_availability_rules = concat(
    [
      {
        # Rule (a) — the one that would have caught the 2026-08-29 outage in 5m.
        key             = "homeassistant-unreachable"
        name            = "Home Assistant unreachable"
        expr            = "probe_success{job=\"integrations/blackbox/homeassistant-http\"}"
        from_seconds    = 600
        evaluator_type  = "lt" # probe_success is 0 (down) / 1 (up); `lt 1` == "== 0"
        threshold       = 1
        for             = "5m"
        no_data_state   = "NoData" # single-vantage probe: NoData is ambiguous, not "healthy"
        severity        = "critical"
        repeat_interval = "1h"
        summary         = "Home Assistant is unreachable — the outside-in HTTP probe (probe_success, job integrations/blackbox/homeassistant-http) has read 0 for 5m. This is the exact signal that sat at 0 for 17 hours during the 2026-08-29 pve3 NIC (e1000e TX hang) outage with nobody paged. First diagnostic: check whether pve3 itself is up (see 'On-prem host unreachable — pve3'). If pve3 is up but HA is down, the HAOS VM or its network is the fault; if pve3 is down, fix the host first — HAOS (VM 100) is USB-pinned to pve3 and cannot migrate."
      },
    ],
    [
      for h in local.onprem_reachability_hosts : {
        key             = "host-unreachable-${h.host}"
        name            = "On-prem host unreachable — ${h.host}"
        expr            = "probe_success{job=\"integrations/blackbox/${h.host}\"}"
        from_seconds    = 600
        evaluator_type  = "lt"
        threshold       = 1
        for             = "5m"
        no_data_state   = "NoData"
        severity        = h.severity
        repeat_interval = h.severity == "critical" ? "1h" : "4h"
        summary         = "On-prem host ${h.host} is unreachable — the outside-in ICMP probe (probe_success, job integrations/blackbox/${h.host}) has read 0 for 5m from the LXC 105 vantage. Something between the prober and the host is down: the host itself, its NIC, or the LAN path. First diagnostic: ping ${h.host} (${h.address}) from another host and check its console. This is the outside-in half of a belt-and-braces pair — the inside-out 'Host metrics silent — ${h.host}' rule fails independently, so if only one of the two fires, suspect the probe/scrape path rather than the host."
      }
    ],
    [
      for host in local.onprem_node_hosts : {
        key  = "host-metrics-silent-${host}"
        name = "Host metrics silent — ${host}"
        # absent_over_time, NOT `up == 0` — see the block comment. Host-local
        # push means a dead host's `up` series goes ABSENT, never 0; verified
        # against the 2026-08-29 pve3 window (series stopped, no zero samples).
        expr            = "absent_over_time(up{job=\"node\", instance=\"${host}\"}[10m])"
        from_seconds    = 600  # must cover the [10m] range in the expr
        evaluator_type  = "gt" # absent_over_time returns 1 when absent; fire on `gt 0`
        threshold       = 0
        for             = "10m"
        no_data_state   = "OK" # EMPTY result == series present == host healthy; do not flip to "Alerting"
        severity        = "warning"
        repeat_interval = "4h"
        summary         = "Host ${host}'s node_exporter metrics have stopped arriving in Mimir — up{job=\"node\", instance=\"${host}\"} has been ABSENT (not 0) for 10m. node_exporter here is host-local push: ${host}'s own Alloy scrapes localhost and remote_writes, so a dead or islanded host makes the series vanish rather than report 0 (verified: during the 2026-08-29 pve3 outage the series simply stopped, with no zero samples). First diagnostic: is the host reachable (see 'On-prem host unreachable — ${host}')? If reachable, its Alloy agent is the fault — `systemctl status alloy` on ${host}; if unreachable, fix the host. This is the inside-out half of a belt-and-braces pair with the ICMP reachability rule; they fail independently."
      }
    ],
    flatten([
      for host in local.onprem_pve_hosts : [
        {
          key             = "thin-pool-filling-${host}"
          name            = "Thin pool filling — ${host}"
          expr            = "max(lvm_thin_pool_data_percent{job=\"node\", instance=\"${host}\"})"
          from_seconds    = 600
          evaluator_type  = "gt"
          threshold       = 85
          for             = "15m"
          no_data_state   = "NoData" # collector silent is not "healthy"
          severity        = "warning"
          repeat_interval = "4h"
          summary         = "${host}'s local-lvm thin pool (pve/data) has been above 85% data for 15m. Autoextend grows it at 80%, so it either failed or the VG has no free extents left. Every guest disk on ${host} lives in this pool; at 100% they all hit write errors together. First diagnostic: `lvs pve/data; vgs pve` on ${host}, then `journalctl -u dm-event` for the extension. Relief: `pct fstrim` the CTs (pve-lxc-fstrim), fstrim inside VMs, or move a disk to another node."
        },
        {
          key             = "thin-pool-critical-${host}"
          name            = "Thin pool nearly full — ${host}"
          expr            = "max(lvm_thin_pool_data_percent{job=\"node\", instance=\"${host}\"})"
          from_seconds    = 600
          evaluator_type  = "gt"
          threshold       = 95
          for             = "5m"
          no_data_state   = "NoData"
          severity        = "critical"
          repeat_interval = "1h"
          summary         = "${host}'s local-lvm thin pool (pve/data) is above 95% data. When it reaches 100% every guest on ${host} gets I/O errors and can corrupt its filesystem. Act now: free space (`pct fstrim`, fstrim in VMs, delete snapshots) or move a guest disk off ${host}. See 'Thin pool filling — ${host}' for diagnostics."
        },
        {
          key             = "thin-pool-metadata-${host}"
          name            = "Thin pool metadata filling — ${host}"
          expr            = "max(lvm_thin_pool_metadata_percent{job=\"node\", instance=\"${host}\"})"
          from_seconds    = 600
          evaluator_type  = "gt"
          threshold       = 80
          for             = "15m"
          no_data_state   = "NoData"
          severity        = "warning"
          repeat_interval = "4h"
          summary         = "${host}'s local-lvm thin pool metadata has been above 80% for 15m. Full metadata fails the pool just like full data, and snapshots consume it fastest. First diagnostic: `lvs -a pve` on ${host}; extend with `lvextend --poolmetadatasize +1G pve/data`."
        },
        {
          key             = "root-fs-low-${host}"
          name            = "Root filesystem low — ${host}"
          expr            = "100 * node_filesystem_avail_bytes{job=\"node\", instance=\"${host}\", mountpoint=\"/\"} / node_filesystem_size_bytes{job=\"node\", instance=\"${host}\", mountpoint=\"/\"}"
          from_seconds    = 600
          evaluator_type  = "lt"
          threshold       = 15
          for             = "15m"
          no_data_state   = "NoData"
          severity        = "warning"
          repeat_interval = "4h"
          summary         = "${host}'s root filesystem has had under 15% free for 15m. On a PVE node / also holds `local` (/var/lib/vz: ISOs, templates, any stray disk image) and /var/log; a full root stops pmxcfs and guest starts. First diagnostic: `du -xsh /var/lib/vz/* /var/log` on ${host}."
        },
        {
          # #338. Presence-based: the `and on()` leaves a value only while BOTH
          # halves hold, so the healthy case is an empty result, hence "OK".
          # The VG half is `lvm_vg_free_bytes` < 10% of the pool size: 10 is
          # kalmia's pve_host_thin_autoextend_percent (roles/pve_host/defaults),
          # the size of one autoextend step. Change both together.
          key             = "thin-pool-no-headroom-${host}"
          name            = "Thin pool over 80% with no VG headroom — ${host}"
          expr            = "max(lvm_thin_pool_data_percent{job=\"node\", instance=\"${host}\", vg=\"pve\"}) and on() (max(lvm_vg_free_bytes{job=\"node\", instance=\"${host}\", vg=\"pve\"}) < 0.1 * max(lvm_thin_pool_size_bytes{job=\"node\", instance=\"${host}\", vg=\"pve\"}))"
          from_seconds    = 600
          evaluator_type  = "gt"
          threshold       = 80
          for             = "10m"
          no_data_state   = "OK" # empty == pool under 80% or the VG can still extend it
          severity        = "warning"
          repeat_interval = "4h"
          summary         = "${host}'s thin pool (pve/data) is above 80% data and the pve volume group has less free space than an autoextend step (under 10% of the pool size, kalmia's pve_host_thin_autoextend_percent). 80 is kalmia's thin_pool_autoextend_threshold, the point where LVM starts refusing new thin volumes, so snapshot-mode vzdump of containers on ${host} fails ('Cannot create new thin volume, free space in thin pool pve/data reached threshold', 2026-11-29 on pve5) while running guests are unaffected. It fires only when both hold, so a pool over 80% whose volume group can still extend it stays quiet until 'Thin pool filling — ${host}' at 85%. First diagnostic: `lvs pve/data; vgs pve` on ${host}. Relief: fstrim guests (`pct fstrim`, `qm guest cmd <vmid> fstrim`), delete snapshots, or move a disk off ${host}."
        },
      ]
    ]),
    [
      {
        key             = "votequorum-qdevice-vote-missing"
        name            = "Cluster QDevice vote missing"
        expr            = "min(corosync_qdevice_votes{job=\"node\", instance=~\"${local.corosync_nodes_re}\"})"
        from_seconds    = 600
        evaluator_type  = "lt"
        threshold       = local.corosync_qdevice_expected_votes
        for             = "10m"
        no_data_state   = "OK" # push metric: silence is 'Quorum metrics silent — <host>'
        severity        = "warning"
        repeat_interval = "4h"
        summary         = "At least one homelab-cluster node has counted no QDevice vote for 10m (corosync_qdevice_votes below ${local.corosync_qdevice_expected_votes}). The cluster can still be quorate on 3 of 5 votes, but it can no longer lose any node: one more failure stops pmxcfs and HA on the rest. Most likely corosync-qnetd on neptune (192.168.139.6) is down; a UGOS firmware update can remove it and its certificates. First diagnostic: `corosync-quorumtool -s` on pve3/pve4/pve5 (Qdevice row '0 ... (votes 2)' = registered but not voting; no row = corosync-qdevice stopped on that node), then `systemctl status corosync-qnetd` and `corosync-qnetd-tool -l` on neptune. Recovery steps for a UGOS reset: lentago/kalmia#445."
      },
      {
        key             = "votequorum-not-quorate"
        name            = "Cluster not quorate"
        expr            = "min(corosync_quorum_quorate{job=\"node\", instance=~\"${local.corosync_nodes_re}\"})"
        from_seconds    = 600
        evaluator_type  = "lt"
        threshold       = 1
        for             = "2m"
        no_data_state   = "OK" # push metric: silence is 'Quorum metrics silent — <host>'
        severity        = "critical"
        repeat_interval = "1h"
        summary         = "At least one homelab-cluster node has reported no quorum for 2m (corosync_quorum_quorate 0, or corosync unreachable on that node). A node without quorum has a read-only /etc/pve: guests can't start, stop or migrate there, and HA fences it. First diagnostic: `pvecm status` on each of pve3/pve4/pve5 to see which partition lost quorum and how many votes it holds (quorum is 3 of 5), and `systemctl status corosync corosync-qdevice` on the reporting node. Check 'Cluster QDevice vote missing' and the host-unreachable rules for the cause."
      },
    ],
    [
      for host in local.onprem_pve_hosts : {
        key  = "votequorum-metrics-silent-${host}"
        name = "Quorum metrics silent — ${host}"
        # Absent or stale corosync textfile while the host itself still pushes.
        expr            = "(absent_over_time(corosync_quorum_quorate{job=\"node\", instance=\"${host}\"}[10m]) or on() (time() - max(node_textfile_mtime_seconds{job=\"node\", instance=\"${host}\", file=~\".*corosync.prom\"}) > 600)) and on() present_over_time(up{job=\"node\", instance=\"${host}\"}[10m])"
        from_seconds    = 600
        evaluator_type  = "gt"
        threshold       = 0
        for             = "10m"
        no_data_state   = "OK" # empty == collector fresh, or host gone (owned by 'Host metrics silent')
        severity        = "warning"
        repeat_interval = "4h"
        summary         = "${host} still pushes node metrics, but its corosync quorum metrics have been missing for a whole 10m window, or its corosync.prom textfile has been over 10m old, and that has held for a further 10m (so about 20m after the collector stopped). While this fires, 'Cluster QDevice vote missing' and 'Cluster not quorate' can't see ${host}. First diagnostic: `systemctl status corosync-quorum-textfile.timer corosync-quorum-textfile.service` and `cat /var/lib/node_exporter/textfile/corosync.prom` on ${host}. If the timer is missing, re-run scripts/deploy-node-exporter.sh there."
      }
    ],
  )
}

# One rule group for all on-prem-availability rules. Same folder, contact point, and
# per-rule routing model as the five groups above. The per-rule
# evaluator_type/threshold/no_data_state/severity/repeat_interval A+C shape is
# the bullpen template reused verbatim (all queries hit Mimir,
# so datasource_uid is hardcoded grafanacloud-prom like the site_probes group).
resource "grafana_rule_group" "onprem_availability" {
  name             = "On-prem availability"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = { for r in local.onprem_availability_rules : r.key => r }

    content {
      # KeepLast on evaluation errors (#238): a transient Grafana Cloud query
      # failure holds the previous state instead of paging a DatasourceError
      # under this rule's severity. The "Loki ingest absence" group keeps
      # "Error" as the canary, so a sustained Cloud outage still notifies.
      name           = rule.value.name
      for            = rule.value.for
      condition      = "C"
      no_data_state  = rule.value.no_data_state
      exec_err_state = "KeepLast"

      # A: the raw Mimir query — probe_success gauge (rules a/b) or
      # absent_over_time(up) (rule c). Kept as a real value, not filtered to
      # empty, so "healthy" reads as a value (a/b) or genuine NoData (c) rather
      # than masquerading as the other.
      data {
        ref_id         = "A"
        datasource_uid = "grafanacloud-prom"

        relative_time_range {
          from = rule.value.from_seconds
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          instant       = true
          range         = false
          editorMode    = "code"
          expr          = rule.value.expr
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "prometheus"
            uid  = "grafanacloud-prom"
          }
        })
      }

      # C: threshold on A. evaluator_type varies per rule (lt for the probe
      # rules, gt for the absent_over_time rule) — same per-rule comparator
      # pattern as the bullpen group.
      data {
        ref_id         = "C"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId = "C"
          type  = "classic_conditions"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
          conditions = [{
            type = "query"
            evaluator = {
              type   = rule.value.evaluator_type
              params = [rule.value.threshold]
            }
            operator = { type = "and" }
            query    = { params = ["A"] }
            reducer  = { type = "last", params = [] }
          }]
        })
      }

      # Reuse the stack's single contact point — every group in this file does.
      # Per-rule routing only; the root notification policy stays untouched.
      # Critical tiers re-notify hourly, warnings every 4h.
      notification_settings {
        contact_point   = grafana_contact_point.site_alerts_email.name
        repeat_interval = rule.value.repeat_interval
      }

      labels = {
        service  = "onprem-availability"
        severity = rule.value.severity
      }

      annotations = {
        summary = rule.value.summary
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Uvularia records pipeline (issue #218) — dashboard + rule group for the
# demonstration client (cluster = "lentago"), via the same module a client
# applies into their own stack (docs/clients/uvularia.md). The dashboard
# (dashboards/uvularia-pipeline.json, uid uvularia-pipeline) is wired here
# rather than through locals.tf so the estate exercises exactly the path a
# client runs. Four rules: served digest behind published (reported after the
# publish) > 30m, Ask function silent 12h, obligation gained an amber or red,
# Ask daily cap below 20%. Loki-sourced, zero new Mimir
# series. Presence-shaped queries, so no_data_state = "OK" (empty = healthy).

variable "uvularia_contact_point" {
  type        = string
  default     = null
  description = "Contact point for the uvularia pipeline rules. null routes to the stack's existing email contact point (Site probe email)."
}

variable "uvularia_repeat_interval" {
  type        = string
  default     = "4h"
  description = "Re-notification interval for still-firing uvularia pipeline rules."
}

variable "uvularia_group_by" {
  type        = list(string)
  default     = null
  description = "Notification grouping labels for the uvularia pipeline rules. null keeps Grafana's default."
}

module "uvularia_pipeline_lentago" {
  source = "./modules/uvularia-pipeline"

  cluster         = "lentago"
  folder_uid      = grafana_folder.lentago.uid
  contact_point   = coalesce(var.uvularia_contact_point, grafana_contact_point.site_alerts_email.name)
  repeat_interval = var.uvularia_repeat_interval
  group_by        = var.uvularia_group_by
}

# ---------------------------------------------------------------------------
# Grafana Cloud usage (#239) — billable metric series against the free tier.
#
# The series budget (ADR-0005) was tracked in ACTIVE series, but Cloud bills
# BILLABLE series: 1 data point per minute per series is included, and faster
# cadences count as extra series. The 15s node push quietly billed ~26k series
# against 10k included for months; the first signal was Grafana's own email.
# This rule watches the billed figure directly from the grafanacloud-usage
# datasource, so the next cadence or cardinality regression pages here first.
#
# The usage metrics are org-level and refresh slowly, so the rule waits 1h
# before firing. The figure only falls once a change has been in effect for a
# while, so expect the rule to fire for some time after a regression is fixed.
# NoData means the usage datasource is missing, not that usage is fine; keep it
# visible.
# ---------------------------------------------------------------------------

resource "grafana_rule_group" "cloud_usage" {
  name             = "Grafana Cloud usage"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 300

  rule {
    name      = "Grafana Cloud billable series near cap"
    condition = "C"
    for       = "1h"

    no_data_state  = "NoData"
    exec_err_state = "Error"

    # A: billable / included metric series for the org (1.0 = at the cap).
    data {
      ref_id         = "A"
      datasource_uid = "grafanacloud-usage"

      relative_time_range {
        from = 3600
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        instant       = true
        range         = false
        editorMode    = "code"
        expr          = "max(grafanacloud_org_metrics_billable_series) / max(grafanacloud_org_metrics_included_series)"
        intervalMs    = 1000
        maxDataPoints = 43200
        datasource = {
          type = "prometheus"
          uid  = "grafanacloud-usage"
        }
      })
    }

    # C: fire above 90% of the included series.
    data {
      ref_id         = "C"
      datasource_uid = "__expr__"

      relative_time_range {
        from = 0
        to   = 0
      }

      model = jsonencode({
        refId = "C"
        type  = "classic_conditions"
        datasource = {
          type = "__expr__"
          uid  = "__expr__"
        }
        conditions = [{
          type = "query"
          evaluator = {
            type   = "gt"
            params = [0.9]
          }
          operator = { type = "and" }
          query    = { params = ["A"] }
          reducer  = { type = "last", params = [] }
        }]
      })
    }

    notification_settings {
      contact_point   = grafana_contact_point.site_alerts_email.name
      repeat_interval = "1d" # Grafana normalises 24h to 1d; writing 24h is a perpetual in-place diff
    }

    labels = {
      service  = "cloud-usage"
      severity = "warning"
    }

    annotations = {
      summary = "Grafana Cloud billable metric series are above 90% of the free tier's included series (grafanacloud_org_metrics_billable_series / grafanacloud_org_metrics_included_series). Billable = active series × data points per minute, and only 1 DPM is included, so check scrape cadence before cardinality: a source scraped faster than 60s bills as several series. Runbook: ADR-0005 amendment; per-job active series via count by (job) ({__name__=~\".+\"}) on grafanacloud-prom."
    }
  }
}

# ---------------------------------------------------------------------------
# Change pipeline (#270, part of #251) — the newest main commit with no live
# event after its propagation budget.
#
# WHY: the absence half of #204. A red main-branch run tells the author; nothing
# tells anyone when a merge never reaches its runtime (a stopped gitops timer, a
# deploy that "succeeded" with the wrong image). ADR-0010 defines a change as
# stuck once the newest main commit of its repo has had no `live` event for
# longer than its surface's budget; these two rules are that definition.
#
# THE QUERY: the head-age series, `unless on (repo, sha)` the live-SHA series,
# then `> budget_seconds` as a Grafana threshold. Dimensions are repo and sha,
# so each stuck repo is its own alert instance (threshold expression, not the
# classic_conditions the groups above use, which collapses to one instance).
#   * Head: `github_branch_head` (betula#134), one line per repo every 5 min
#     with sha / committed_at / observed_at. Age = observed_at - committed_at,
#     so it is at most one poll stale. The topk keeps only the newest head when
#     a merge lands inside the 10m window, so a superseded commit never alerts.
#   * Gitops repos: a `live` event (any surface) carrying the head SHA in 24h.
#   * Terraform repos: every one path-filters its `push` trigger, so a docs-only
#     merge produces no apply job at all, and "no apply carries the head SHA"
#     would fire after every such merge. The head is only expected to apply
#     when a terraform push run exists for it (the gate), and it counts as live
#     once that SHA has a successful `(terraform )?apply` job (joined to its
#     run's head_sha on (repo, run_id, run_attempt), as the "In flight" panel
#     does) or a successful terraform run (the apply job can skip by design).
#     Known gap: the feed only emits completed runs, so a run that never
#     completes never opens the gate.
#   * drosera and betula are in both lists: the gitops side (alloy, Firewalla)
#     reports every main commit; the terraform side catches a failed apply of
#     a terraform-touching merge while the gitops surface is current.
#
# Repos with no surface (the uvularia templates, repo-template, …) never match
# a selector, so they never alert. Adding a surface is one line in a list below.
#
# no_data_state = "OK": the query returns a series only for a repo whose head
# is not live, so empty is the healthy case (same stance as the presence checks
# above). If `github_branch_head` itself stops, this group goes quiet rather
# than firing; that feed's absence is an ingest-absence concern.
#
# Budgets from ADR-0010 § Propagation budgets. Firing needs budget + `for`
# (5m, so one late tick does not page) + up to one 5-min head poll: a stuck
# gitops change fires 15–20 min after its merge.
locals {
  # Repos whose runtime emits a `<source>_live` event for every main commit.
  change_pipeline_gitops_repos = [
    "lentago/drosera", # drosera_live, alloy-lxc105
    "lentago/betula",  # betula_live, Firewalla
  ]

  # Repos that apply terraform on merge; apply-success counts as live (v1).
  change_pipeline_terraform_repos = [
    "lentago/.github",
    "lentago/kalmia",
    "lentago/claytonia",
    "lentago/drosera",
    "lentago/betula",
    "lentago/solidago",
  ]

  # Site repos probed by sites-live (sites_live). Every main push deploys.
  change_pipeline_site_repos = [
    "lentago/site-lentago-dev",
    "lentago/site-icecreamtofightwith-com",
    "lentago/site-pondviewlane-com",
  ]

  # Each list as a LogQL regex. A regex dot is `\\.` inside the LogQL string
  # (CLAUDE.md § LogQL string escapes), which is "\\\\." in HCL source.
  change_pipeline_repo_re = {
    for k, repos in {
      gitops    = local.change_pipeline_gitops_repos
      terraform = local.change_pipeline_terraform_repos
      sites     = local.change_pipeline_site_repos
    } : k => "(${join("|", [for r in repos : replace(r, ".", "\\\\.")])})"
  }

  # Head age in seconds by (repo, sha), newest head per repo only.
  change_pipeline_head = {
    for k, re in local.change_pipeline_repo_re : k => "(max by (repo, sha) (last_over_time({log_source=\"github_branch_head\", cluster=\"lentago\", repo=~\"${re}\"} | json sha=\"sha\", committed_at=\"committed_at\", observed_at=\"observed_at\" | label_format head_age=`{{ sub (toDate \"2006-01-02T15:04:05Z07:00\" .observed_at | unixEpoch) (toDate \"2006-01-02T15:04:05Z07:00\" .committed_at | unixEpoch) }}` | unwrap head_age | __error__=\"\" [10m])) and on (repo, sha) topk by (repo) (1, max by (repo, sha) (max_over_time({log_source=\"github_branch_head\", cluster=\"lentago\", repo=~\"${re}\"} | json sha=\"sha\", observed_at=\"observed_at\" | label_format observed_ts=`{{ toDate \"2006-01-02T15:04:05Z07:00\" .observed_at | unixEpoch }}` | unwrap observed_ts | __error__=\"\" [10m]))))"
  }

  # SHAs any `live` event reported in the last 24h, by (repo, sha).
  change_pipeline_live = {
    for k, re in local.change_pipeline_repo_re : k => "count by (repo, sha) (count_over_time({pipeline=\"change\", stage=\"live\", cluster=\"lentago\", repo=~\"${re}\"} | json sha=\"sha\" | __error__=\"\" [24h]))"
  }

  # Terraform push runs on main, by (repo, sha): any conclusion (the gate) and
  # successful only (nothing left to apply).
  change_pipeline_tf_run = {
    for k, extra in { any = "", success = " | conclusion=\"success\"" } : k => "count by (repo, sha) (count_over_time({log_source=\"github_actions_run\", cluster=\"lentago\", repo=~\"${local.change_pipeline_repo_re.terraform}\"} | json event=\"event\", branch=\"branch\", workflow=\"workflow\", conclusion=\"conclusion\", sha=\"head_sha\" | event=\"push\" | branch=\"main\" | workflow=~\"(?i)terraform\"${extra} | __error__=\"\" [24h]))"
  }

  # Successful apply jobs, carried to their run's head_sha.
  change_pipeline_tf_applied = "count by (repo, sha) (count by (repo, run_id, run_attempt) (count_over_time({log_source=\"github_actions_job\", cluster=\"lentago\", repo=~\"${local.change_pipeline_repo_re.terraform}\"} | json run_id=\"run_id\", run_attempt=\"run_attempt\", job_name=\"job_name\", conclusion=\"conclusion\" | conclusion=\"success\" | job_name=~\"(?i)(.* / )?(terraform )?apply\" | __error__=\"\" [24h])) + on (repo, run_id, run_attempt) group_left (sha) (0 * max by (repo, run_id, run_attempt, sha) (count_over_time({log_source=\"github_actions_run\", cluster=\"lentago\", repo=~\"${local.change_pipeline_repo_re.terraform}\"} | json run_id=\"run_id\", run_attempt=\"run_attempt\", sha=\"head_sha\" | __error__=\"\" [24h]))))"

  change_pipeline_rules = [
    {
      key            = "gitops-terraform"
      name           = "Change stuck — gitops and terraform"
      budget_seconds = 600
      expr           = "(${local.change_pipeline_head.gitops} unless on (repo, sha) ${local.change_pipeline_live.gitops}) or ((${local.change_pipeline_head.terraform} and on (repo, sha) ${local.change_pipeline_tf_run.any}) unless on (repo, sha) (${local.change_pipeline_tf_run.success} or ${local.change_pipeline_tf_applied}))"
      surface        = "its gitops surface has not reported it (alloy-gitops.timer on LXC 105 for drosera, the Firewalla gitops timer for betula) or its terraform apply did not succeed"
    },
    {
      key            = "sites"
      name           = "Change stuck — sites"
      budget_seconds = 1200
      expr           = "${local.change_pipeline_head.sites} unless on (repo, sha) ${local.change_pipeline_live.sites}"
      surface        = "no site serves it in version.json (check the repo's deploy workflow, then the sites-live probe on LXC 105)"
    },
  ]
}

resource "grafana_rule_group" "change_pipeline" {
  name             = "Change pipeline"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  dynamic "rule" {
    for_each = { for r in local.change_pipeline_rules : r.key => r }

    content {
      # KeepLast on evaluation errors (#238), as in the groups above.
      name           = rule.value.name
      for            = "5m"
      condition      = "C"
      no_data_state  = "OK"
      exec_err_state = "KeepLast"

      # A: head age in seconds for each (repo, sha) not yet live. The windows
      # live in the LogQL itself; the range below only bounds the evaluation.
      data {
        ref_id         = "A"
        datasource_uid = "grafanacloud-logs"
        query_type     = "instant"
        # query_type must mirror the model's queryType (#221).

        relative_time_range {
          from = 86400
          to   = 0
        }

        model = jsonencode({
          refId         = "A"
          expr          = rule.value.expr
          queryType     = "instant"
          editorMode    = "code"
          intervalMs    = 1000
          maxDataPoints = 43200
          datasource = {
            type = "loki"
            uid  = "grafanacloud-logs"
          }
        })
      }

      # B: one number per series, keeping the repo and sha labels.
      data {
        ref_id         = "B"
        datasource_uid = "__expr__"

        relative_time_range {
          from = 0
          to   = 0
        }

        model = jsonencode({
          refId      = "B"
          type       = "reduce"
          expression = "A"
          reducer    = "last"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
        })
      }

      # C: past the surface's budget. A threshold keeps one instance per series.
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
          expression = "B"
          datasource = {
            type = "__expr__"
            uid  = "__expr__"
          }
          conditions = [{
            evaluator = {
              type   = "gte"
              params = [rule.value.budget_seconds]
            }
          }]
        })
      }

      # The red-main alert (#204) has not landed; this is the contact point
      # every group in this file uses, and the one #204 will reuse.
      notification_settings {
        contact_point   = grafana_contact_point.site_alerts_email.name
        repeat_interval = "6h"
      }

      labels = {
        service  = "change-pipeline"
        severity = "warning"
      }

      annotations = {
        summary     = "{{ $labels.repo }}: main head {{ slice $labels.sha 0 7 }} is not live {{ humanizeDuration $values.B.Value }} after its merge (budget ${rule.value.budget_seconds / 60}m)."
        description = "The newest main commit of {{ $labels.repo }} ({{ $labels.sha }}) has no live event: ${rule.value.surface}. Merged {{ humanizeDuration $values.B.Value }} ago. Change — Pipeline: https://${var.grafana_stack_slug}.grafana.net/d/change-pipeline?var-repo={{ urlquery $labels.repo }}"
      }
    }
  }
}

# ---------------------------------------------------------------------------
# CI runners (#292): a self-hosted Actions job queued for more than 15 min.
#
# A runner that is offline or wedged (LXC 115's kalmia/claytonia agents, or
# a pe-publish guard that killed its runner, kalmia#206) shows only as a job
# "Waiting for a runner to pick up this job" until GitHub fails it at 24h.
# betula's GitHub collector samples queued jobs every 5 min into
# `github_actions_queued` (one line per queued job per tick; contract agreed
# with betula on #292: repo, workflow, run_id, run_attempt, job_id, job_name,
# status, runner_labels, self_hosted, queued_at, observed_at, age_s,
# html_url). It reads jobs, not runs, because a run reports `in_progress` as
# soon as its hosted jobs start, while its self-hosted apply still waits.
#
# The query, threshold included, lives in logql/self-hosted-queued.logql so
# scripts/tests/logql/run.py runs this exact expression against a real Loki
# (the logql-test workflow). The selector names no repo or cluster: a new
# runner is one more entry in betula's collector config, with no change here.
#
# no_data_state = "OK": the query returns a series only for a job over budget,
# so empty is the healthy case, as in the Change pipeline group. A dead
# collector would also look empty; the github_branch_head entry in the Loki
# ingest absence group pages for that instead.
#
# The [10m] window spans two ticks, so one missed tick does not resolve a
# firing alert. The cost: max_over_time keeps the job's last over-budget
# sample in range, so an alert stays firing for up to 10 min after a runner
# takes the job, then resolves. A job picked up after 15 min has still fired. A job
# held by a `concurrency:` group may report `queued` too; more than 15 min
# behind another apply is a stall worth an email either way.
# ---------------------------------------------------------------------------
resource "grafana_rule_group" "ci_runners" {
  name             = "CI runners"
  folder_uid       = grafana_folder.lentago.uid
  interval_seconds = 60

  rule {
    name = "Self-hosted job queued"
    # The 15-min threshold is already the persistence guard.
    for            = "0s"
    condition      = "C"
    no_data_state  = "OK"
    exec_err_state = "KeepLast"

    # A: age in seconds of each self-hosted job queued for more than 900 s.
    data {
      ref_id         = "A"
      datasource_uid = "grafanacloud-logs"
      query_type     = "instant"
      # query_type must mirror the model's queryType (#221).

      relative_time_range {
        from = 600
        to   = 0
      }

      model = jsonencode({
        refId         = "A"
        expr          = trimspace(file("${path.module}/logql/self-hosted-queued.logql"))
        queryType     = "instant"
        editorMode    = "code"
        intervalMs    = 1000
        maxDataPoints = 43200
        datasource = {
          type = "loki"
          uid  = "grafanacloud-logs"
        }
      })
    }

    # B: one number per job, keeping its labels.
    data {
      ref_id         = "B"
      datasource_uid = "__expr__"

      relative_time_range {
        from = 0
        to   = 0
      }

      model = jsonencode({
        refId      = "B"
        type       = "reduce"
        expression = "A"
        reducer    = "last"
        datasource = {
          type = "__expr__"
          uid  = "__expr__"
        }
      })
    }

    # C: A already drops jobs under budget, so any returned series fires.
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
        expression = "B"
        datasource = {
          type = "__expr__"
          uid  = "__expr__"
        }
        conditions = [{
          evaluator = {
            type   = "gt"
            params = [0]
          }
        }]
      })
    }

    notification_settings {
      contact_point   = grafana_contact_point.site_alerts_email.name
      repeat_interval = "6h"
    }

    labels = {
      service  = "ci-runners"
      severity = "warning"
    }

    annotations = {
      summary     = "{{ $labels.repo }}: self-hosted job \"{{ $labels.job_name }}\" ({{ $labels.workflow }}) has been queued for {{ humanizeDuration $values.B.Value }}."
      description = "No self-hosted runner has picked up this job for more than 15 minutes, so the runner serving {{ $labels.repo }} is probably offline or wedged. Check the repo's Settings → Actions → Runners, then the runner's guest. GitHub fails the job at 24h. Job: {{ $labels.html_url }}"
    }
  }
}
