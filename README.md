# a14a-org/github-runner-image

Custom self-hosted GitHub Actions runner image for a14a-org's fleet. Extends
[`myoung34/github-runner`](https://github.com/myoung34/docker-github-actions-runner)
with the toolchain the fleet's CI workflows expect.

## What's in it

| Tool | Source |
|---|---|
| Runner agent, `gh`, `git`, `curl`, `jq` | inherited from a digest-pinned `myoung34/github-runner:ubuntu-noble` |
| Node.js 24 (>= 24.22.1) + `npm` | NodeSource apt repo |
| Bun 1.4.4 (installed to `/usr/local/bin/bun`) | version-pinned `bun.sh/install` |
| Python 3 + `pip` | apt package |
| `build-essential` (gcc, make) | apt package |
| Docker CLI 29 with buildx and compose (`/usr/bin/docker`) | inherited from the base image |
| `gosu` 1.19 (the base entrypoint drops to the runner user with it) | built from source with a current Go |
| `git-lfs` 3.8.1 | inherited from the base image |
| Google Chrome stable (`/opt/google/chrome/chrome`, Playwright's `chrome` channel) | Google's apt repository |

Left out on purpose: podman, buildah and skopeo (no workflow uses them), the
Docker daemon with containerd and runc (jobs use the host's Docker through the
mounted socket, so `START_DOCKER_SERVICE=true` does not work here), and
Node 20 for actions, which runner 2.339.0 and later no longer ship. An action
that still says `using: node20` runs on Node 24.

The Docker CLI is included but **needs `/var/run/docker.sock` mounted into
the container** to actually invoke Docker. That mount is configured in
Coolify, not here.

The base is pinned to the **`ubuntu-noble`** tag, not `latest`. `latest` tracks
`ubuntu-focal`, and Ubuntu 20.04 is out of standard support and predates the
userland Playwright needs for WebKit — a browser gate on focal fails to launch
WebKit on a missing `libwebpmux.so.3` regardless of `playwright install
--with-deps`. Keep the base on a dated Ubuntu tag so a base refresh cannot
silently move the fleet across a distro release.

Two behaviour changes came with 24.04 and are worth knowing before debugging a
workflow against it:

- **Python is externally managed (PEP 668).** `pip install` into the system
  interpreter now refuses with `externally-managed-environment`. Use a virtual
  environment or `pipx`; reach for `--break-system-packages` only deliberately.
- **glibc moved.** Anything a workflow cached under `_work` that was compiled
  against focal should be rebuilt on the first run after the upgrade.

Renovate should update the inherited image digest deliberately. Treat that
update as an entrypoint/lifecycle change and repeat the persistence proof below
before promoting it to Coolify.

## How it's published

`.github/workflows/release.yml` builds and pushes to
`ghcr.io/a14a-org/github-runner-image` on every push to `main` (as `:latest`) and
on every `v*` tag (as `:X.Y.Z` and `:X.Y`, without the `v`: git tag `v0.3.0`
publishes image tag `0.3.0`).

## How to update the runner

Tag a new version locally:

```bash
git tag v0.2.0
git push origin v0.2.0
```

CI builds the image, pushes to ghcr.io.

Then roll it out on the host with `runner-rollout.sh` (in `/usr/local/bin` on
a14a-node-0), by digest, never through a Coolify restart: a Coolify-level
start recreates all runners at once and kills running jobs.

```bash
RUNNERS=runner-4 runner-rollout.sh sha256:<digest>   # canary on one runner
gh workflow run runner-canary.yml -R a14a-org/scalarops-ai   # until runner-4 passed it
runner-rollout.sh sha256:<digest>                    # the rest, runner-2 last
```

The script waits for each runner to be idle, recreates it, waits for
"Listening for Jobs", and puts a runner back on its previous digest if it does
not come up. Afterwards set the same digest in Coolify's stored compose, or a
Coolify redeploy brings the old image back.

Do not leave production workers on `:latest`. Promote an immutable version tag
after the image workflow is green so a future restart cannot silently change
the runner agent or its entrypoint behavior.

## Coolify lifecycle contract

The base image treats any non-empty `EPHEMERAL` value as enabled. In
particular, `EPHEMERAL=false` still registers an ephemeral runner and GitHub
deletes that registration after a job. Reusable workers must therefore satisfy
all of these invariants:

- `EPHEMERAL` is absent from the `Runner.Listener` process environment. The
  service entrypoint should explicitly unset it before executing the inherited
  entrypoint because Coolify may inject a value that is not present in the
  Compose source.
- Every replica has a fixed, unique `RUNNER_NAME`; do not generate a new name
  on every container start.
- Every replica has its own named volume mounted at `/runner/config` and sets
  `CONFIGURED_ACTIONS_RUNNER_FILES_DIR=/runner/config`.
- `DISABLE_AUTOMATIC_DEREGISTRATION=true` prevents an ordinary container stop
  from deleting the server-side registration.
- Registration files are never shared between replicas.

## Runner agent updates

GitHub stops sending jobs to a self-hosted runner that falls too far behind the
current runner release, and the runner keeps showing online and idle while it
happens. That is what stopped the fleet on 2026-11-05: the documented rule is an
update within 30 days of a newer release, and in practice 2.336.0 runners lost
jobs 30 days after 2.338.0 came out.

The runners keep themselves current by updating in place, which only works when
the service entrypoint starts the agent through `./run.sh`:

```
unset EPHEMERAL; exec /entrypoint.sh ./run.sh
```

Do not start `./bin/Runner.Listener run --startuptype service` directly. In
service mode the Listener exits to let an outside service manager finish the
update; in a container that exit stops the container, the update is lost, and
the runner comes back on the image's version every morning. `run.sh` waits for
the update to finish and relaunches the new agent inside the same container.
This was proven on 2026-11-09 with runner-4 started on 2.336.0: it updated
itself to 2.338.2 without a container restart and took a job afterwards.

An in-place update lives in the container layer, so a recreate (including the
nightly `runner-recycle` on the host) brings back the image's version until
GitHub pushes the update again. That is harmless, but keep the base digest from
drifting far: merge Renovate's base digest PR at least once a quarter.

`host-watch.sh` on the host posts to Slack when a runner passes the documented
30-day window or when runner-2 (the learning rollback monitor) has run no job
for two hours.

After any lifecycle change, prove persistence rather than relying on container
health alone:

1. record the three fixed runner names and GitHub agent IDs;
2. run at least two sequential probe jobs through the pool;
3. restart each container one at a time;
4. confirm the same names and agent IDs reconnect; and
5. run another protected repository workflow before removing stale offline
   registrations.

Keep a recoverable backup of `.runner`, `.credentials`, and
`.credentials_rsaparams` while changing volumes or entrypoints. Never print
their contents.

## Credentials and incident handling

Store the organization runner credential only as a masked Coolify secret. To
rotate it, install the replacement, prove all workers reconnect and complete
jobs, then revoke the previous credential. Never paste the service environment
or rendered Compose source into logs, issues, or chat.

If GitHub serves an invalid or expired certificate, stop registration retry
loops and retain the registration volumes. Do not disable TLS verification,
backdate the host clock, or permanently pin an upstream IP. Resume workers only
after the affected GitHub hostname presents a valid chain again.

The current Docker socket mount gives CI jobs control of the host Docker
daemon. Treat it as an interim compatibility seam: keep workflow permissions
minimal and move the runner pool to a dedicated host or isolated Docker daemon
before considering the fleet fully hardened.

## Verifying

After the runner restarts, dispatch the probe workflow at
`a14a-org/cantrip/.github/workflows/runner-probe.yml` (or any private repo
with that workflow) — it prints versions of every tool.
