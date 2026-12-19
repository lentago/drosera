# alloy-host — gitops deploy for the central Alloy collector

These files make the **central Alloy** on the grafana-stack LXC (currently
**LXC 105**, `192.168.139.20`, on pve5) deploy itself from `origin/main`,
instead of being hand-patched. They mirror the kiosk's gitops loop
(`homeassistant-config/kiosk-host/`).

| File | Installed to | Role |
|---|---|---|
| `gitops-pull.sh` | run in place from the clone | fetch `origin/main`, validate, reload Alloy on drift, restart it if down |
| `alloy-gitops.service` | `/etc/systemd/system/` | oneshot that runs the script |
| `alloy-gitops.timer` | `/etc/systemd/system/` | fires the service every 5 min |

## Deploy model

`alloy-gitops.timer` fires every 5 minutes. `gitops-pull.sh`:

1. `flock`s against concurrent runs; refuses unless the checkout is on `main`.
2. `git fetch origin main`; if already up to date it takes the no-op fast path
   (Alloy is never reloaded on a quiet poll) — but still runs the liveness
   guard (step 5).
3. On divergence: `git reset --hard origin/main`. If `alloy/` or
   `docker-compose.yml` changed, validates the new config **out-of-band**:
   `docker run --rm -v <repo>/alloy:/etc/alloy:ro <image> fmt
   /etc/alloy/config.alloy`, where `<image>` is parsed from the `alloy` service
   in `docker-compose.yml` (not hardcoded). This doesn't depend on the running
   container. On failure the script rolls the working tree back and skips the
   apply, leaving the last-good in-memory config running.
4. Applies the smallest reload for what changed:
   - `docker-compose.yml` changed → `docker compose up -d` (recreate).
   - `alloy/` changed → `docker kill --signal=HUP alloy` (config reload). The
     `./alloy` **directory** mount (see `docker-compose.yml`) means the
     container sees the new files; single-file mounts would not.
   - anything else (docs, scripts, terraform) → no reload.
5. **Liveness guard** (every run, including the no-op path): if the `alloy`
   container isn't running (`docker inspect` — missing, Exited, or
   Restarting), the checked-out config is validated out-of-band. If it passes,
   the script logs `WARN` and runs `docker compose up -d`; if it fails, it logs
   `ERROR` and leaves the container alone. A down container **never** causes a
   commit rollback.

Log: `/var/log/alloy-gitops.log` (timestamped, leveled, rotates at 1 MB).

**`live` event.** Each tick also pushes one change-pipeline event to the Alloy
Loki receiver on the same box (`http://127.0.0.1:3100/loki/api/v1/push`), so
Grafana can see which commit this collector runs
([ADR-0010](../docs/adr/0010-change-pipeline-keyed-by-sha.md)). The payload
carries `sha` (now checked out), `previous_sha`, `repo`, `surface=alloy-lxc105`,
`applied_at`, and `result`: `noop` on a quiet tick, `applied` after a deploy,
`rolled_back` after a config failed validation (`sha` is then the commit kept,
`previous_sha` the one rejected). The push is telemetry only: if the receiver
is down the script logs a `WARN` and carries on with an unchanged exit code.
See it in Explore with `{log_source="drosera_live", cluster="lentago"} | json`.
For a dry run, point `ALLOY_GITOPS_LIVE_URL` at another URL.

The `alloy-gitops.{service,timer}` units are **bootstrap-only** — deliberately
not managed by the loop they drive, so a broken update can't leave the host
unable to fix itself.

## Bootstrap (one-time, on the LXC)

The Alloy compose dir at `/opt/drosera` (`/opt/homelab-observability` until 2026-10-30, #169) must be a
real git clone. The compose project, and so the WAL volume `drosera_alloy-data`, take their
name from the directory.
Cloud-push tokens live in untracked, gitignored files (`.env`,
`alloy/ha_token`) and are preserved across the conversion. So is
`alloy/snmp_auth.yml`, the SNMP community for the SG2008 switches (#363):
Alloy does not load the config while that file is missing, so carry it over
with the other two.

```bash
cd /opt
# 1. Preserve the gitignored secrets from the existing hand-copied dir.
cp drosera/.env /root/alloy-env.bak
cp drosera/alloy/ha_token /root/alloy-ha_token.bak

# 2. Stop Alloy and swap the hand-copied dir for a fresh clone (the named
#    volume drosera_alloy-data — the WAL — is NOT removed).
cd /opt/drosera && docker compose down
cd /opt && mv drosera drosera.precutover
git clone https://github.com/lentago/drosera.git drosera

# 3. Restore the secrets, then bring Alloy back up on the new dir mount.
cp /root/alloy-env.bak       drosera/.env
cp /root/alloy-ha_token.bak  drosera/alloy/ha_token
cd drosera && docker compose up -d

# 4. Install + enable the gitops timer (bootstrap-only).
install -m 0644 alloy-host/alloy-gitops.service /etc/systemd/system/
install -m 0644 alloy-host/alloy-gitops.timer   /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now alloy-gitops.timer

# 5. Verify: a manual run should be a no-op once main is deployed.
systemctl start alloy-gitops.service
tail -n 5 /var/log/alloy-gitops.log

# Once verified, remove the old copy: rm -rf /opt/drosera.precutover
```

## Quick commands

```bash
# Force an immediate pull (don't wait for the timer)
systemctl start alloy-gitops.service
# Watch the loop
tail -f /var/log/alloy-gitops.log
# Pause the loop while hand-iterating on the LXC
systemctl stop alloy-gitops.timer
```

Reach the LXC from the workstation: `ssh root@192.168.139.230 …` then
`pct exec 105 -- bash`, or `ssh root@192.168.139.230 "pct exec 105 -- bash -s"`
(stdin pipes through to the container).

## Rolling back an Alloy image change

The image tag lives in `docker-compose.yml`, so a version change deploys like
any other merge: the timer recreates the container on the new image. To go
back, revert that commit on `main`; the next tick recreates the container on
the old image. If the older Alloy cannot read the write-ahead log the newer one
left in the `drosera_alloy-data` volume, stop the container, remove the volume
(`docker compose down && docker volume rm drosera_alloy-data`) and bring it up
again. The WAL is only the remote-write buffer, so that loses the samples not
yet sent, a few minutes at most while Grafana Cloud is reachable.

The v1.6.1 to v1.21.3 move (#363) was tried locally first: v1.21.3 replayed a
WAL written by v1.6.1 and every component came up healthy.
