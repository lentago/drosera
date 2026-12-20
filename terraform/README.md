# Terraform — Grafana Cloud

Manages everything in the `lentago` Grafana Cloud stack as code: dashboards, folders,
data sources, contact points, notification policies, alert rules, and service accounts.

Dashboard JSON files live in [`../dashboards/`](../dashboards/) and are the source of truth.
Terraform rewrites the original self-hosted datasource UIDs (`loki`, `prometheus`) to the
Grafana Cloud UIDs (`grafanacloud-logs`, `grafanacloud-prom`) at apply time, so the JSON
files stay portable. Note these are the datasource **UIDs** (`grafanacloud-<service>`), not
their stack-prefixed **names** (`grafanacloud-lentago-{logs,prom}`) — panels reference
datasources by UID, so rewriting to the name produces a dangling ref that silently falls
back to the default datasource. The exact mapping lives in [`locals.tf`](locals.tf); verify
against a live stack with the `curl … /api/datasources | jq '.[]|{uid,name}'` snippet there.
Terraform reads them via `file()` and pushes them to Grafana Cloud — never the other way
around. Drift introduced via the Grafana UI gets overwritten on the next `apply`.

## State

Remote state in **S3** ([`backend.tf`](backend.tf)): solidago's state bucket
`solidago-tfstate-365184644049`, key `drosera/terraform.tfstate`, region
`us-east-1`, with DynamoDB lock table `solidago-tfstate-lock`. The bucket is versioned +
encrypted, so the old "back up the local `tfstate` to the NAS" step is gone — S3 is the
single authoritative store shared by local runs and CI.

Local `terraform` uses your own AWS creds (the `default` profile / `cpitzi-iac` user); CI
assumes the `drosera-github-actions-terraform` OIDC role (defined in solidago's `modules/iam`), scoped to **only**
this state key + the lock table — it cannot touch solidago's own state. (History: state was
laptop-local until 2026-06-19, migrated into S3 to enable apply-on-merge — see CI below. Until
#169 the key was `homelab-observability/terraform.tfstate` and the role
`homelab-observability-github-actions-terraform`, from before the 2026-07-04 rename.)

**Never point `backend.tf` at a new key without copying the state first** (`terraform init
-migrate-state`). From an empty key the next apply would try to create every dashboard,
folder and rule group again. The `plan` and `apply` jobs refuse to run when `terraform state
list` is empty.

## Prerequisites

- Terraform `>= 1.5` (for `import` blocks)
- direnv loading `../.envrc` so `GRAFANA_URL` and `GRAFANA_AUTH` are in your shell
- Service account token in `GRAFANA_AUTH` with **Admin** role on the stack
- AWS creds in your shell (the `default` profile / `cpitzi-iac` user) with access to the S3
  state bucket + lock table — `terraform init`/`plan`/`apply` read & write remote state

## Day-to-day

```bash
cd terraform
terraform init           # one time, or after provider/backend changes
terraform plan           # show drift / pending changes
terraform apply          # apply locally — or just merge to main (see CI below)
```

## CI / apply-on-merge

The [`terraform` workflow](../.github/workflows/terraform.yml) runs on every PR and push
touching `terraform/**` or `dashboards/**`:

- **PR** → `validate` (fmt + validate) and `plan` (posts the diff as a PR comment).
- **push to `main`** → `validate` then **`apply -auto-approve`** — merging a dashboard
  change deploys it automatically; no manual `terraform apply` needed.

CI authenticates to Grafana via the `GRAFANA_URL` / `GRAFANA_AUTH` repo secrets, and to AWS
(for S3 state) via GitHub **OIDC**, assuming
`arn:aws:iam::365184644049:role/drosera-github-actions-terraform`. The role can read and write
this state key and use the lock table. It can also read betula's state key
(`betula/terraform.tfstate`, lentago/solidago#268) for the Axiom query token in
[`datasources.tf`](datasources.tf). That read covers betula's **whole state object**, not just
the one output: all three Axiom token values (two ingest tokens and the query token) and every
other attribute betula keeps in state. betula records that as an accepted risk of serving
every consumer from one state key (lentago/betula#119 option A; betula's `terraform/README.md`,
*Reading a token from another repo*). Every job that assumes this role can make that read,
including the `plan` job on a pull request from a branch of this repo. The `apply` job uses a `terraform-apply`
concurrency group so two quick merges serialize instead of racing.

The site-probe alerting in [`alerts.tf`](alerts.tf) adds one more required input:
`TF_VAR_alert_email` — the recipient address for the site-probe alert contact point. It is a
**repo secret** (not committed: drosera is a public repo) exposed to the `plan` and `apply`
jobs as an env var, exactly like the Grafana secrets. Two operational prerequisites: (1) add the
`TF_VAR_alert_email` repo secret, and (2) the `GRAFANA_AUTH` service-account token must carry
alert-rule write scope — a token scoped for dashboards only will fail the apply when it
reaches the `grafana_rule_group` / `grafana_contact_point` resources.

The site traffic panels in [`plugins.tf`](plugins.tf) add one more, following the same
repo-secret pattern:

| Secret | Feeds | What it must be |
|---|---|---|
| `TF_VAR_GRAFANA_CLOUD_ACCESS_POLICY_TOKEN` | `TF_VAR_grafana_cloud_access_policy_token` | A Grafana **Cloud access policy** token with `stack-plugins:read`, `stack-plugins:write`, `stack-plugins:delete`. Backs every `grafana_cloud_plugin_installation` in `plugins.tf` (Axiom, Graphviz, Network Weathermap NG). |

Their Axiom datasource in [`datasources.tf`](datasources.tf) needs no secret here. Its token,
`cjp-solidago-alb-query` (query on `cjp-solidago-alb` only), is read from betula's state, the
`axiom_tokens` output (#313; lentago/betula#119). betula owns the token, so a rotation happens
there. When betula regenerates it, the old value stays valid for 48 hours, and drosera must
apply within that window to pick up the new one. **Only a push to `main` matching the
workflow's path filter runs the apply; nothing schedules one, and the workflow has no manual
trigger.** So a betula rotation needs a drosera merge that runs the apply inside the window,
or the live datasource keeps the lapsed token with nothing alerting. Removing that coupling is
#319. A precondition on `grafana_data_source.solidago_axiom` fails the plan if the entry is
missing, null or empty. Until #313 the token came from a `TF_VAR_AXIOM_API_TOKEN` repo secret,
which #313 retires.

**The Cloud token is not the same thing as `GRAFANA_AUTH`, and one cannot substitute for the
other.** `GRAFANA_AUTH` is a *stack* service-account token: it manages dashboards, folders,
datasources, and alert rules through the stack API. Installing a plugin is a *Grafana Cloud
Portal* operation on a different API with its own auth, which is why `plugins.tf` declares an
aliased `provider "grafana"` (`alias = "cloud"`) rather than reusing the default provider.
Mint the Cloud token in the Grafana Cloud Portal under Access Policies, not in the stack's
service-account UI.

### Why these variables carry a `validation` block

Every secret-backed variable here declares `validation { length(trimspace(...)) > 0 }`, and
that is load-bearing rather than decorative.

**"No default" does not catch an unset secret in CI.** GitHub Actions renders a reference to a
missing repo secret as an **empty string**, not an error — so `TF_VAR_axiom_api_token=""` (the
Axiom datasource's variable until #313) reached Terraform as a perfectly valid value for a variable that has no default. The plan
succeeds and the apply ships an empty credential. This was observed, not theorised: PR #173's
plan passed cleanly at 01:10Z on 2026-07-25 with `Plan: 2 to add, 4 to change`, thirteen
minutes before either new secret existed.

The `validation` block is what actually fails the run, at plan time, with a message naming the
secret. Add one to any future secret-backed variable in this repo.

This is the same failure shape as lentago/solidago#143, where an unreplaced `PLACEHOLDER`
value in Secrets Manager left the ECS log pipeline dead for 16 days: a credential that is
present, well-formed to every system that touches it, and wrong. Prefer guards that assert a
secret is *usable* over ones that merely assert it is *set*.

### Live-drift warning

Both the PR `plan` job and the `apply` job run `scripts/tf-drift.sh`, a
`terraform plan -refresh-only` that lists every `grafana_dashboard` /
`grafana_rule_group` whose live state differs from last-applied state
(live-only edits). On a PR the list is prepended to the plan comment and the
job summary ("⚠ Live drift: …"); on merge the apply log gets one
`overwriting live-only changes on <addr>` line per resource. It is advisory
only — it never blocks a plan or apply, and a failed refresh just warns.
See #153 and CLAUDE.md § Live dashboard edits.

The comparison treats an empty list and null as equal. After an apply the provider
stores an unset `notification_settings` list (`group_by`, `mute_timings`) as null, and a
refresh reads it back as `[]`, so without this every rule group looked drifted after any
update to it (#290). Every other difference is still reported. `scripts/tests/tf-drift-test.sh`
checks both halves against fixture plans, in the `tf-drift-test` workflow; run it locally
after changing the script.

## Alert-rule LogQL tests

A rule whose LogQL is worth testing keeps it in [`logql/`](logql/), and the rule reads it
with `file()`. [`scripts/tests/logql/run.py`](../scripts/tests/logql/run.py) pushes a case's
fixture lines into a real Loki, runs that same file as an instant query, and compares the
result with the case's `expected.json`. The `logql-test` workflow runs every case on each
PR. To run one locally:

```bash
docker run -d --rm --name loki-test -p 127.0.0.1:3100:3100 grafana/loki:3.4.2
python3 scripts/tests/logql/run.py terraform/logql/self-hosted-queued.logql \
  scripts/tests/logql/self-hosted-queued
```

Use a fresh Loki for each run: lines left from an earlier push can change the result.

It tests the query only, including any threshold written into the `.logql` file. The rule's
Terraform attributes (`no_data_state`, `for`, the Grafana-side threshold expressions) are
not exercised; review those in the plan.

### Dashboard panel LogQL

The same runner tests panel queries, read straight out of the dashboard JSON that Terraform
uploads. With one argument it takes a case directory whose `checks.json` lists the checks.
Each check names a panel target as `dashboards/<file>.json#<panel id>/<refId>` and gives the
expected vector, or `"kind": "lines"` with the rendered log lines. Grafana variables
(`$project`, `$__range` and so on) are filled from the fixture's `vars`, and a check can
override them with its own: the empty-range checks point `$project` at a project with no
events. The fixture is pushed once for all of a case's checks:

```bash
scripts/tests/logql/render.sh /tmp/rendered
LOGQL_RENDERED_DIR=/tmp/rendered python3 scripts/tests/logql/run.py scripts/tests/logql/runner-fleet-runtime
```

The runner-fleet spend panels carry `__RUNNER_JOB_COST__`, which [`runner-cost.tf`](runner-cost.tf)
fills at apply time from `claude-cost-export/pricing.json` (#304), so their raw JSON does not
run. `render.sh` renders the dashboard offline with the same module, and `run.py` reads the
rendered copy from `LOGQL_RENDERED_DIR`; it refuses an expression that still holds a placeholder.
Run each case against a fresh Loki: lines pushed by an earlier case stay in the window.

`runner-fleet-runtime` covers the runtime split and the unknown-cost state on *Claytonia —
Runner Fleet* (#303). Its fixture mixes Claude lines with numeric and null cost, a Gemini line
with null cost, and lines from before the `runtime` label. `runner-fleet-pricing` prices Gemini
and Codex jobs from their per-model tokens: one job per priced model at a hand-computed figure,
a price change by finish date, multi-model jobs in the shape of the Phase 1 gate runs, and the
jobs that must stay unknown. A server-side pass does not prove a
panel renders: Grafana's frontend parses LogQL more strictly than Loki does (see the escape note
in `CLAUDE.md`), and it names and lays out the values itself (see the stat and table note there),
so check the panels in Grafana after the apply.

## Service accounts

[`service_accounts.tf`](service_accounts.tf) defines the stack service accounts that
other systems authenticate as. **Terraform creates the account and its role. It never
mints the account's tokens.** A `grafana_service_account_token` resource would store the
key in remote state, and the token has to be copied to its host by hand anyway. Tokens
are minted by hand in the stack UI, under the account defined here (lentago/.github
ADR-0011 rule 4, "Terraform holds slots, not values"). The provider does not track
tokens it did not create, so later applies leave a hand-minted token alone.

| Account | Role | Used by | Token lives at |
|---|---|---|---|
| `brasenia-viewer` | Viewer | brasenia's Grafana producer on pub, which renders dashboards into wall panes through `GET /render/d/<uid>` ([brasenia ADR-0017](https://github.com/lentago/brasenia/blob/main/docs/adr/0017-grafana-panes-rendered-on-pub.md)) | `/etc/brasenia/grafana-token` on pub, root-only, loaded by `brasenia-grafana.service` with `LoadCredential` |

**Minting the `brasenia-viewer` token** (one time, after CI has applied the account):

1. In `https://lentago.grafana.net`, go to **Administration → Users and access → Service
   accounts**, open `brasenia-viewer`, choose **Add service account token**, name it
   `brasenia pub`, and copy the value (shown once; it starts `glsa_`). Grafana's default
   is **no expiry**. The fleet has no expiry policy yet (lentago/.github#243 tracks a
   credential register with expiry dates). If you set one, record the date there: an
   expired token gives no warning, and the panes simply leave the wall at their TTL.
2. Put it on pub with the no-echo command in brasenia's
   [`producers/grafana/README.md` § The token](https://github.com/lentago/brasenia/blob/main/producers/grafana/README.md#the-token).
   It writes the file under `umask 077` and restarts the unit. Keep the token out of
   shell history, chat, issues and this repo.
3. Check that it works: the next render writes `dashboard.png` into each slot's pane
   directory, and `journalctl -u brasenia-grafana` on pub shows no token or render
   error.

To rotate it, mint a new token, place it the same way, then delete the old one from the
account. To revoke it, delete the token in the stack; the panes leave the wall at their
TTL. Removing or renaming `grafana_service_account.brasenia_viewer` without a `moved`
block destroys the account and revokes every token under it.

The `terraform-iac` account (CI's `GRAFANA_AUTH`) is not managed here. The credential
Terraform authenticates with stays outside the config it drives.

## Adopting a new resource that already exists in Cloud

1. Add an `import` block in `imports.tf`:

   ```hcl
   import {
     to = grafana_dashboard.my_new_dashboard
     id = "my-dashboard-uid"
   }
   ```

2. Add the matching `resource` definition in the appropriate `.tf` file.
3. Run `terraform plan` — it should show "1 to import, 0 to add" with no diff.
4. Run `terraform apply`.
5. (Optional) Remove the `import` block once the resource is in state.

## Creating a new dashboard from scratch

1. Drop a JSON file in `../dashboards/`.
2. Add an entry to the matching per-group map (`lab_dashboards`, `claytonia_dashboards`, `solidago_dashboards`, or `sites_dashboards`) in [`locals.tf`](locals.tf) (the `grafana_dashboard` resources use `for_each` over those maps in [`dashboards.tf`](dashboards.tf)). All four land in the single `Lentago` folder — the maps survive because they differ in JSON pre-processing, not placement. Give the dashboard a `<Group> — <What>` title so it clusters in the flat list.
3. Add a matching `import` block in [`imports.tf`](imports.tf) if the dashboard was already created in the UI (otherwise Terraform creates it on first apply).
4. `terraform apply`.
