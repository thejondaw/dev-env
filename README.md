# dev-env

Local development environment for a small startup - **$0, no cloud**.
Clone the repository, enter the directory, and everything needed to run, change and test
the applications is installed for you.

The environment is a cheap imitation of production: the same container images, Helm charts,
database engine, secrets mechanism and GitOps flow. Only configuration values differ.

## Getting started

**1. Install [mise](https://mise.jdx.dev) - once per laptop.** It is the only tool you install by hand:
mise installs everything else, pinned in [`.mise.toml`](.mise.toml).

```sh
curl https://mise.run | sh
```

Activate it in your shell, then open a new terminal:

```sh
echo 'eval "$(~/.local/bin/mise activate bash)"' >> ~/.bashrc              # bash
echo 'eval "$(~/.local/bin/mise activate zsh)"' >> ~/.zshrc                # zsh
echo '~/.local/bin/mise activate fish | source' >> ~/.config/fish/config.fish  # fish
```

**2. Clone & enter the directory:**

```sh
git clone git@github.com:thejondaw/dev-env.git
cd dev-env
mise trust      # once: allow this repository to run its setup
cd .            # re-enter: tools, git hooks & dependencies are installed automatically
```

Entering the directory always brings the environment up to date - only what changed is installed.

**3. Work:**

```sh
mise tasks        # list all tasks
mise run test     # unit tests of both applications
mise run lint     # platform checks - the same as CI
mise run report   # known bugs of the applications: ESLint & vulnerable dependencies (reports/)
```

**4. Install [Docker](https://docs.docker.com/engine/install/)** - the second and last manual install
(a system service: mise can't and shouldn't install it). On Ubuntu:

```sh
sudo apt install -y docker.io docker-buildx   # buildx: BuildKit builder, Ubuntu ships it separately
sudo usermod -aG docker $USER                 # then log out & back in
```

Then check the environment - Docker access, RAM, disk, ports - with fix hints for your OS:

```sh
mise run doctor
```

**5. Run the applications in Kubernetes:**

```sh
mise run up       # local cluster + platform (~1-2 min first time, ~15 s after "stop")
mise run dev      # dev loop: deploy PostgreSQL, api & web, then watch your changes
                  # open http://web.localhost:8080, edit apps/*/src - the page updates in ~2 s
mise run deploy   # or a one-off deploy of the production images (as in CI), then
mise run e2e      #   end-to-end checks: page, API, network policies, hardening, known bugs - the same as CI
mise run grafana  # dashboards, metrics & alerts: addresses and the admin password
mise run scenario:db-outage   # reproduce known bugs, watch Grafana -> "Known bugs (dev)"
mise run scenario:load        #   (see "Known bugs" below)
mise run prod     # production: Argo CD keeps namespace prod equal to the branch main
mise run stop     # free RAM, keep data
mise run down     # delete everything
```

**Cluster on another machine** (a VM, a home server)? The ingress listens on that machine's localhost only -
the applications have known vulnerabilities and must not be reachable from the network.
Open an SSH tunnel from your laptop and use the same kind of URL:

```sh
ssh -N -L 8081:localhost:8080 user@vm-address   # keep it open; Ctrl+C closes the tunnel
# browser on your laptop: http://web.localhost:8081
```

- `*.localhost` always resolves to your own machine, so the request goes into the tunnel
- `http://<vm-ip>:8080` doesn't work on purpose: the port isn't open to the network, and the ingress routes by host name
- `8081` on your side in case your laptop runs its own cluster on `8080`; any free port works

**System requirements:** 6 GB RAM (4 GB works, tight), 2 CPUs, 25 GB disk. Cluster, apps & monitoring take ~2.5 GB;
production (`mise run prod`) ~0.8 GB more.
Kubernetes evicts pods when the disk is ~90% full. `mise run doctor` checks all of it;
`deploy` and `dev` stop early with a clear message if the cluster or its platform is not ready.

> Ubuntu Server with LVM gives the root volume only half of the disk by default.
> Check `sudo vgs` - if `VFree` is not 0: `sudo lvextend -r -l +100%FREE /dev/ubuntu-vg/ubuntu-lv`

<details>
<summary>NixOS</summary>

Prebuilt tool binaries need [nix-ld](https://github.com/nix-community/nix-ld):

```nix
programs.nix-ld.enable = true;
```

Install mise with `curl https://mise.run | sh` as above, not from nixpkgs:
the package there may be older than `min_version` in `.mise.toml`.

</details>

## Local cluster

Defined in [`cluster/k3d.yaml`](cluster/k3d.yaml): one-node [k3s](https://k3s.io) in containers via [k3d](https://k3d.io).

| What | Address |
|---|---|
| Web application | `http://web.localhost:8080` |
| Grafana | `http://grafana.localhost:8080` - dashboards & logs without login (start with *Known bugs (dev)*); admin password: `mise run grafana` |
| Prometheus, Alertmanager | `http://prometheus.localhost:8080`, `http://alertmanager.localhost:8080` |
| Argo CD, production | `http://argocd.localhost:8080` - without login, read-only; `http://web.prod.localhost:8080` (after `mise run prod`) |
| Ingress (Traefik) | `http://<app>.localhost:8080` - this machine only (other machines: SSH tunnel, see above) |
| Image registry | `127.0.0.1:5001` - same image name on the host and inside the cluster |
| Kubernetes API | `127.0.0.1:6550`, kubeconfig in `.kube/config` (project-local), default namespace `dev` |

Platform installed by `mise run up` (skipped when unchanged - a repeated `up` takes seconds):

| Component | Config | What for |
|---|---|---|
| [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack) | [`cluster/platform/kube-prometheus-stack.yaml`](cluster/platform/kube-prometheus-stack.yaml) | metrics, alerts, dashboards |
| [Loki](https://grafana.com/docs/loki/latest/) | [`cluster/platform/loki.yaml`](cluster/platform/loki.yaml) | log storage |
| [Fluent Bit](https://docs.fluentbit.io) | [`cluster/platform/fluent-bit.yaml`](cluster/platform/fluent-bit.yaml) | log collector on every node |
| [CloudNativePG](https://cloudnative-pg.io) | [`cluster/platform/cloudnative-pg.yaml`](cluster/platform/cloudnative-pg.yaml) | PostgreSQL operator |
| [Argo CD](https://argo-cd.readthedocs.io) | [`cluster/platform/argo-cd.yaml`](cluster/platform/argo-cd.yaml) | GitOps for production - installed by `mise run prod` |

### Observability

Prometheus collects metrics every 15 s and keeps them for 3 days (survives `mise run stop`):

| Source | What it tells |
|---|---|
| Ingress (Traefik) | requests, status codes & latency per app - what visitors of web get |
| PostgreSQL (CloudNativePG) | connections, transactions, locks, replication |
| Containers (kubelet, kube-state-metrics) | CPU, memory, throttling, restarts, readiness |
| Node (node-exporter) | the machine itself: CPU, memory, disk |

Trimmed for a laptop: k3s runs the whole control plane in one process, and its endpoints serve ~110k series
about Kubernetes internals - 90% of everything, nothing about the apps. They're dropped; what's left is ~12k.
Grafana ships dashboards for Kubernetes, the node, CloudNativePG and the known bugs of the apps;
alerts are in Alertmanager and Grafana.

> NetworkPolicies apply to new connections only: an open connection (Prometheus keeps them alive)
> survives a policy change. E2E checks run on a fresh cluster in CI for that reason.

**Logs** of every container: Fluent Bit -> Loki (3 days, survives `mise run stop`) -> Grafana, Explore -> Loki:

```logql
{namespace="dev", app="web"}                          # all lines of web
{namespace="dev", app="web"} | stream="stderr"        # what the app wrote to stderr - errors
{namespace="dev"} |= "Error"                          # lines containing "Error", all apps
{namespace="dev", app="postgresql"} |= "connection authorized"   # database logins: user, database
```

- Labels (fast filters): `namespace`, `app`, `container`. Per line: `pod`, `stream` (stdout/stderr) -
  few labels keep Loki fast and small
- Lines arrive as the app wrote them; JSON is parsed at query time: `| json`
- A Node.js stack trace is one entry, not one per line
- PostgreSQL logs every login (`log_connections`): an audit trail, and the only per-user count of new
  connections - `pg_stat_database` counts per database, and the metrics exporter logs in there too (~15/min)

## Deployment

The same Helm charts run locally and in production - only values differ.

```
deploy/
├── charts/app/        # one chart for both Node.js services (api, web)
├── charts/database/   # PostgreSQL cluster (CloudNativePG)
├── charts/checks/     # synthetic checks, alerts & the "Known bugs" dashboard for the apps
├── argocd/            # production: the applications of namespace prod for Argo CD
└── values/
    ├── api.yaml, web.yaml, database.yaml   # what differs between services
    └── local.yaml, prod.yaml               # what differs between environments
```

[`skaffold.yaml`](skaffold.yaml) builds the images, pushes them to the local registry and deploys
four Helm releases to the `dev` namespace: `db`, `api`, `web`, `checks`.

| Task | Image | On change |
|---|---|---|
| `mise run dev` | `dev` stage of the Dockerfile | `src/**` - file copied into the container, node restarts (~2 s, no rebuild); anything else - rebuild |
| `mise run deploy` | production stage (same as CI) | one-off deploy |
| `mise run undeploy` | - | remove the releases, keep the cluster |

`mise run dev` streams logs of both apps; Ctrl+C removes the releases (database included).
Skaffold settings live in [`.skaffold/config`](.skaffold/config): no usage data is sent to Google.

| Security | |
|---|---|
| Network policies | only web can reach api, only api can reach PostgreSQL, web only via ingress; metrics & synthetic checks only for Prometheus |
| Containers | non-root (UID 10001), read-only root filesystem, all capabilities dropped |
| Database password | generated by the operator into a Secret - never stored in Git |

### Production (GitOps)

`mise run prod` installs [Argo CD](https://argo-cd.readthedocs.io) and namespace `prod` - the same charts with
[`prod.yaml`](deploy/values/prod.yaml): 3 replicas of each app, PostgreSQL primary + 2 replicas.
Nobody deploys to prod: Argo CD keeps it equal to the branch `main` - to change prod, merge into `main`.

```
root Application "prod" (scripts/cluster.sh)
  -> deploy/argocd on main: one Application per app - prod-db, prod-api, prod-web, prod-checks
    -> deploy/charts/<chart> + deploy/values/<app>.yaml + prod.yaml, images ghcr.io/...:sha-<commit>
```

- **Images**: built, scanned & signed by CI from every commit of `main`; Argo CD fills in the commit it deploys
  (`sha-$ARGOCD_APP_REVISION_SHORT`) - prod runs images of exactly that code, nothing is built for it
- **Self-healing**: a manual change in prod (`kubectl scale`, `edit`) is reverted within seconds; a resource removed
  from Git is deleted
- **Alerts**: `AppOutOfSync` - prod differs from Git, `AppUnhealthy` - deployed but not working (e.g. the image
  isn't published yet: new pods wait, old ones keep serving) - [`deploy/argocd/rules`](deploy/argocd/rules)
- **Monitoring**: synthetic checks & alerts as in dev, Grafana -> *Known bugs (prod)*
- **Telegram**: critical alerts of prod (a bot writes to your chat; "resolved" too) - see [Secrets](#secrets-sops--age)
- **Failover**: delete the PostgreSQL primary - a replica takes over, the page fails for ~3 s:
  `kubectl -n prod delete pod "$(kubectl -n prod get cluster db -o jsonpath='{.status.currentPrimary}')"`

| Task | |
|---|---|
| `mise run prod` | Argo CD + prod; first sync ~2 min. Try a branch before merging: `PROD_REVISION=<branch> PROD_IMAGE_TAG=develop mise run prod` (CI publishes images for `develop` & `main` only) |
| `mise run prod:remove` | delete prod - applications & databases, Telegram alerts; Argo CD stays |
| `mise run grafana` | addresses & the admin password of Argo CD (to sync or change by hand) |
| `mise run alerts:test` | a test alert to Telegram |

### Secrets (SOPS + age)

Secrets live in Git encrypted: [SOPS](https://getsops.io) encrypts the values of a file, [age](https://age-encryption.org)
keys decide who can decrypt. Encrypted files are named `*.enc.yaml`; [`.sops.yaml`](.sops.yaml) lists the public keys
they are encrypted for. The private key never leaves your machine: `~/.config/sops/age/keys.txt`
(`SOPS_AGE_KEY_FILE` in [`.mise.toml`](.mise.toml)).

The one secret here: the Telegram bot for prod alerts - [`cluster/telegram/secret.enc.yaml`](cluster/telegram).
`mise run prod` decrypts it straight into the cluster (a Secret in `prod`, never written to disk) and adds the route
for Alertmanager: **critical** alerts of **prod** only - warnings are known bugs that fire by design and stay in
Grafana. Without the key (CI, someone else's clone) prod works the same, Telegram alerts are just off.

Set up Telegram alerts:

1. A bot: [@BotFather](https://t.me/BotFather) -> `/newbot` -> the token. Send your bot any message, then open
   `https://api.telegram.org/bot<token>/getUpdates` -> your chat id is in `"chat":{"id":...}`
2. `mise run secrets:edit` - the first run creates your age key & `.sops.yaml`, then opens the file decrypted in
   `$EDITOR`: replace both `REPLACE-ME`, save. sops encrypts it again on save
3. `mise run prod`, then `mise run alerts:test` - a message within ~30 s
4. Commit `.sops.yaml` & `cluster/telegram/secret.enc.yaml` - only the values are encrypted, the rest stays readable

| Situation | What to do |
|---|---|
| Another machine of yours (a VM) | copy the key: `ssh <vm> 'mkdir -p ~/.config/sops/age'` then `scp ~/.config/sops/age/keys.txt <vm>:.config/sops/age/` |
| Another maintainer | they send their **public** key (`age-keygen -y ~/.config/sops/age/keys.txt`); add it to `.sops.yaml`, then `sops updatekeys cluster/telegram/secret.enc.yaml` |
| Key lost | the file can't be decrypted by anyone: delete the key's line in `.sops.yaml` & the file, revoke the token in @BotFather, start again |
| Token leaked | revoke it in @BotFather (`/revoke`), `mise run secrets:edit` with the new one, `mise run prod` |

Guards: `mise run lint:sops` fails if any `*.enc.yaml` is not encrypted (also a git hook), gitleaks has a rule for
Telegram bot tokens in any file ([`.gitleaks.toml`](.gitleaks.toml)).

## Git hooks

Installed automatically when you enter the directory ([lefthook](https://lefthook.dev), config in [`lefthook.yml`](lefthook.yml)).

| Hook | Checks | On failure |
|---|---|---|
| `pre-commit` | secrets (gitleaks; `*.enc.yaml` really encrypted - sops), YAML (yamllint), Dockerfiles (hadolint), shell scripts (shellcheck), alert rules (promtool, lokitool), GitHub workflows (actionlint, zizmor) | **blocks** the commit |
| `pre-commit` | application code (ESLint) | report only |
| `commit-msg` | [Conventional Commits](https://www.conventionalcommits.org) (cocogitto) | **blocks** the commit |
| `pre-push` | Helm charts (helm lint, local & prod values) | **blocks** the push |
| `pre-push` | misconfigurations in rendered Kubernetes manifests & Dockerfiles (Trivy) | **blocks** the push |
| `pre-push` | unit tests | **blocks** the push; full output only on failure |

Hooks give fast feedback on your laptop. CI is the real gate - hooks can be skipped with `--no-verify`.

## CI

[GitHub Actions](.github/workflows/ci.yml) on every pull request to `develop` and `main`, and on every push to them.
CI runs **the same mise tasks** as the hooks, with the same pinned tool versions -
run any of them locally to reproduce a CI failure:

| Job | Task | Checks |
|---|---|---|
| Lint platform code | `mise run lint` | YAML, Dockerfiles, shell scripts, Helm charts, alert rules (PromQL, LogQL), misconfigurations (Trivy on rendered manifests - what the cluster really gets), GitHub workflows, secrets in the whole git history; pull request title is a Conventional Commit (it becomes the squash commit message) |
| Unit tests | `mise run test` | both applications |
| Application report | `mise run report` | ESLint & vulnerable dependencies (Trivy) - **logged, never blocks**: job summary, artifact `application-report`, [Security tab](../../security/code-scanning) for `develop` & `main` |
| Image (api, web) | `mise run image:build <app>` | production stage of the Dockerfile, SBOM (CycloneDX), base image vulnerabilities (report only) |
| E2E in k3d | `mise run up`, `mise run e2e` | a fresh cluster with exactly the images built above: page through the ingress, API, network policies (allowed paths work, everything else is blocked), non-root & read-only filesystem at runtime, metrics & logs collection, synthetic checks, every known bug detected (database outage included) and shown on the dashboard; prints the platform's memory footprint |
| Publish image | - | `develop` & `main` only (or a manual run), after lint, unit tests & E2E passed: push to GHCR, keyless signature & signed SBOM - see below |
| CI OK | - | all jobs above passed - the single required check for merging |

Workflow security: actions pinned to commit SHAs, read-only token, no credentials left in the checkout,
tool downloads checked against `mise.lock`, workflows audited by [zizmor](https://docs.zizmor.sh).
Only the job that publishes to the Security tab can write security events, and it runs no repository code.

### Images

`ghcr.io/thejondaw/dev-env/<app>` with tags `sha-<commit>` (immutable) and the branch name (moves) - deploy by digest.
The published image is the very tarball CI built and scanned - no rebuild between the scan and the registry.
Signed with [cosign](https://docs.sigstore.dev) keyless: no signing keys exist, the signature certifies
"built by `.github/workflows/ci.yml` of this repository". Check it (the exact command is in the job summary):

```sh
cosign verify ghcr.io/thejondaw/dev-env/api@sha256:<digest> \
  --certificate-identity 'https://github.com/thejondaw/dev-env/.github/workflows/ci.yml@refs/heads/develop' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
cosign verify-attestation --type cyclonedx ...   # same flags - the signed SBOM
```

Scanner exceptions live next to the code, each with a reason: [`.hadolint.yaml`](.hadolint.yaml), [`.trivyignore.yaml`](.trivyignore.yaml).
Trusted image registries (instead of Trivy's cloud-only default): [`.trivy/trusted-registries.yaml`](.trivy/trusted-registries.yaml).

**Branch protection** ([`.github/rulesets/`](.github/rulesets), applied with `mise run github:rulesets`):
`develop` and `main` accept changes only through pull requests with a green **CI OK** -
squash merge into `develop`, merge commit into `main`; no force pushes, no deletion, no bypass for admins.

## Applications

| App | Description |
|---|---|
| [`apps/web`](apps/web) | Frontend (Express, Jade) - calls the API |
| [`apps/api`](apps/api) | Backend (Express) - reads time from PostgreSQL |

```
browser -> web -> api -> PostgreSQL
```

> **The applications contain known bugs on purpose, and their code is not fixed.**
> The platform's job is to **detect and log** them: tests, scanners, logs, alerts.
> Platform code (charts, cluster config, CI) blocks a merge on failure;
> application code only gets a report.

### Known bugs and how the platform detects them

Grafana -> dashboard **Known bugs (dev)**: a row per bug with the signals that show it - red there is expected.
Alerts carry the label `bug=<id>` and fire by design. E2E checks that every bug is detected and every panel shows data.
In [`deploy/charts/checks`](deploy/charts/checks): [`rules/`](deploy/charts/checks/rules),
synthetic checks in [`values.yaml`](deploy/charts/checks/values.yaml), [`dashboards/`](deploy/charts/checks/dashboards).

| Bug (`id`) | What happens | Detected by |
|---|---|---|
| `web-error-handler` | a missing page throws in the error handler (`res.render()` gets an object) - visitors get a bare "Not Found" | synthetic check: 404 must show the app's error page (`WebErrorPageBroken`); stack traces in logs (`WebErrorHandlerThrows`) |
| `api-connection-per-request` | a new `pg.Pool` per request - every request opens a database connection and hashes the password (SCRAM): the API spends its CPU on logins | database logins by the API's user, ~1 per request instead of ~0 (PostgreSQL log, `APIConnectionPerRequest`); CPU throttling |
| `api-request-uuid` | web reads `request_uuid` from the API, the API never sends it | synthetic check of the API contract (`APIResponseLacksRequestUUID`) |
| `api-no-response` | on a database error the API logs it and never responds - callers hang | database errors in logs (`APIDatabaseErrors`); the API check fails (`APINotAnswering`) - while the database is down |
| `deprecated-node-api` | old express calls a deprecated Node.js API (DEP0066) - may break on a runtime upgrade | warning in logs (`DeprecatedNodeAPI`, info) |
| web crash on an unexpected API response | `body[0]` of an empty response - uncaught exception, the process exits | container restarts (`AppContainerRestarted`); unit test `test.failing` |
| web needs `API_HOST` | unset - web calls `undefined/api/status`, every page fails | the deploy sets it ([`deploy/values/web.yaml`](deploy/values/web.yaml)); if lost - page check (`WebPageBroken`), 5xx at the ingress (`WebServerErrors`) |
| vulnerable dependencies | `request`, `node-uuid`, `jade`, old express | CI: application report & GitHub Security tab |

Two bugs show only under special conditions. Reproduce them and watch the dashboard
([`scripts/scenario.sh`](scripts/scenario.sh)):

| Task | What happens | What it shows (measured locally) |
|---|---|---|
| `mise run scenario:db-outage [seconds]` | the database goes down for 180 s (CloudNativePG hibernation: pods stop, data stays), then comes back | `api-no-response`: a page opened during the outage never loads - the API never answers, web never gives up. Alerts in ~1-2 min; the apps recover by themselves ~20 s after the database. E2E runs this too |
| `mise run scenario:load [seconds] [visitors]` | parallel visitors on the page (60 s, 10 visitors) | `api-connection-per-request`: one database login per page view; the API at its CPU limit (250m) ~95% of the time - ~8 pages/s, 1.2 s per page |

## Stack

| Layer | Tool | Production analog |
|---|---|---|
| Toolchain | mise | CI runner image |
| Git hooks | lefthook | first stage of CI |
| Kubernetes | k3d (k3s in containers) | managed Kubernetes |
| Registry | k3d registry | GHCR (signed images, SBOM) |
| Ingress | Traefik | cloud load balancer + ingress |
| Deploy | Helm (one chart, values per environment) | same chart |
| Releases | cocogitto: version from Conventional Commits, GitHub Releases | release-please, semantic-release |
| Dev loop | Skaffold + `node --watch` + file sync | - |
| Database | CloudNativePG | managed PostgreSQL |
| Secrets | SOPS + age (Telegram bot token, encrypted in Git) | Vault / Secrets Manager, External Secrets |
| GitOps | Argo CD (`prod` namespace follows `main`) | Argo CD |
| Observability | Prometheus + Alertmanager + Grafana, Loki + Fluent Bit | same stack |
| CI | GitHub Actions | - |

## Roadmap

- [x] 0. Foundation - repository, conventions
- [x] 1. Toolchain - mise
- [x] 2. Local quality gate - lefthook
- [x] 3. Cluster - k3d, registry, Traefik
- [x] 4. Dev loop - Helm, Skaffold, CloudNativePG
- [x] 5. CI - GitHub Actions: lint, tests, application report, signed images, E2E in k3d, branch protection
- [x] 6. Bug detection - Prometheus, Loki, Grafana: alerts, a dashboard & a scenario for every known bug
- [x] 7. "Production" - Argo CD, releases, SOPS (Telegram alerts)

## Workflow

- Branches: `main` (production), `develop` (integration), `feat/*`, `fix/*`, `hotfix/*`
- Feature PRs go to `develop` (squash merge), releases go to `main` (merge commit)
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org) - the pull request title becomes
  the commit on `develop`; CI checks it
- Versions follow [SemVer](https://semver.org), decided by the commits since the last release

### Releases

A release is a merge of `develop` into `main`; prod follows `main` (Argo CD). [cocogitto](https://docs.cocogitto.io)
reads the commits since the last release: `fix` -> patch, `feat` -> minor, `!` / `BREAKING CHANGE` -> major
(minor while the version is 0.x). Only `chore`, `docs`, `ci`, ... -> no new version.

```sh
mise run release:preview   # the next version & release notes - changes nothing
mise run release           # opens (or updates) the pull request develop -> main with them; needs gh
```

Merge it with **Create a merge commit**. CI on `main` then publishes the images of the merge commit, tags it
`vX.Y.Z`, adds `X.Y.Z` to the images (same digest - the signature stays valid) and publishes a
[GitHub Release](https://github.com/thejondaw/dev-env/releases) with the notes. All of it in
[`ci.yml`](.github/workflows/ci.yml) (job `release`) & [`scripts/release.sh`](scripts/release.sh); nobody tags by hand.

A version is a tag, not a commit: `main` & `develop` change through pull requests only, so there is no CHANGELOG.md
or version file to commit - the release notes live in GitHub Releases. A `hotfix/*` branch goes to `main` the same
way (a patch release), then into `develop`.
