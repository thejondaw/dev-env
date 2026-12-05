# local-k8s-platform

[![CI](https://github.com/thejondaw/local-k8s-platform/actions/workflows/ci.yml/badge.svg?branch=develop)](https://github.com/thejondaw/local-k8s-platform/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/thejondaw/local-k8s-platform)](https://github.com/thejondaw/local-k8s-platform/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[![CI](https://github.com/thejondaw/dev-env/actions/workflows/ci.yml/badge.svg?branch=develop)](https://github.com/thejondaw/dev-env/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/thejondaw/dev-env)](https://github.com/thejondaw/dev-env/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

Local Kubernetes dev environment. **$0, no cloud.**
Same images, charts, DB, secrets & GitOps as "prod" - only values differ.

Apps `apps/api` & `apps/web` have known bugs **ON PURPOSE**. Code is NOT fixed - platform DETECTS bugs.

## Start

Linux, 4 GB RAM min (8 recommended). Copy-paste for your system.

### 1. Docker + git

Ubuntu / Debian / Fedora:

```sh
sudo apt install -y git curl 2>/dev/null || sudo dnf install -y git curl
curl -fsSL https://get.docker.com | sudo sh
sudo systemctl enable --now docker
sudo usermod -aG docker $USER
```

Arch:

```sh
sudo pacman -S --needed git curl docker docker-buildx
sudo systemctl enable --now docker
sudo usermod -aG docker $USER
```

NixOS - add to `/etc/nixos/configuration.nix` (`<you>` = your user), then `sudo nixos-rebuild switch`:

```nix
virtualisation.docker.enable = true;
users.users.<you>.extraGroups = [ "docker" ];
programs.nix-ld.enable = true; # mise downloads prebuilt binaries
environment.systemPackages = with pkgs; [ git curl ];
```

### 2. mise

```sh
curl https://mise.run | sh
```

Hook into your shell - ONE line, for your shell:

```sh
echo 'eval "$(~/.local/bin/mise activate bash)"' >> ~/.bashrc                  # bash
echo 'eval "$(~/.local/bin/mise activate zsh)"' >> ~/.zshrc                    # zsh
echo '~/.local/bin/mise activate fish | source' >> ~/.config/fish/config.fish  # fish
```

### 3. Log out & back in

Docker group & mise apply only to NEW sessions. Reboot works too.

### 4. Run

```sh
git clone https://github.com/thejondaw/local-k8s-platform.git
cd local-k8s-platform
mise trust && cd .   # Installs everything else (~2 min first time)
mise run doctor      # Check: all green?
mise run up          # Cluster + platform
mise run deploy      # Apps -> namespace dev
mise run prod        # Argo CD + prod from main. Prints all URLs
```

## Commands

All: `mise tasks`

| `mise run ...` | What |
|---|---|
| `up` / `stop` / `down` | Cluster: create / pause / DELETE |
| `dev` | Dev loop (file sync) |
| `deploy` / `e2e` | Prod-like deploy to `dev` / end-to-end checks |
| `urls` | Addresses & passwords |
| `scenario:db-outage` / `scenario:load` | Reproduce bugs, watch Grafana |
| `prod` / `prod:remove` | Argo CD + namespace `prod` from `main` |
| `telegram` / `telegram:test` | Set up Telegram alerts / test alert |
| `lint` / `test` / `report` | Same as CI |
| `release:preview` / `release` | Next version / PR `develop` -> `main` |

## URLs

| | |
|---|---|
| App dev | http://web.localhost:8080 |
| App prod | http://web.prod.localhost:8080 |
| Grafana | http://grafana.localhost:8080 - home: cluster. Menu **Drilldown -> Logs**: logs |
| Prometheus | http://prometheus.localhost:8080 |
| Alertmanager | http://alertmanager.localhost:8080 |
| Argo CD | http://argocd.localhost:8080 |

Listens on 127.0.0.1 ONLY - apps are vulnerable.
Other machine: `ssh -N -L 8081:localhost:8080 host`, then http://web.localhost:8081

## Map

```
apps/                 api & web (Node.js) + Dockerfiles
cluster/
  k3d.yaml            Cluster: node, registry, ingress
  platform/           Platform Helm values: monitoring, logs, PostgreSQL operator, Argo CD
  telegram/           Alert route + ENCRYPTED bot token
deploy/
  charts/app/         Chart for api & web
  charts/database/    PostgreSQL cluster
  charts/checks/      Synthetic checks, alert rules, Known bugs dashboard
  values/             Per app & per env (local.yaml, prod.yaml)
  argocd/             Prod: app-of-apps
scripts/              What mise tasks run
.github/              CI, branch rules, release notes template
.mise.toml            Tools (PINNED) & tasks
skaffold.yaml         Build & deploy to dev
lefthook.yml          Git hooks
```

## Tools

| Tool | Role | Driven by |
|---|---|---|
| mise | Installs pinned tools, runs tasks | `.mise.toml`, `mise.lock` |
| Docker | Runs cluster, builds images | System service |
| k3d | Kubernetes (k3s) in Docker + image registry | `cluster/k3d.yaml` |
| Traefik | Ingress `*.localhost:8080` | Built into k3s |
| Helm | Installs platform & apps | `scripts/cluster.sh`, Skaffold, Argo CD |
| Skaffold | Build -> registry -> deploy to `dev` | `skaffold.yaml` |
| CloudNativePG | PostgreSQL: replicas, failover, passwords | `deploy/charts/database` |
| Prometheus | Metrics & alert rules | `cluster/platform/kube-prometheus-stack.yaml`, `deploy/charts/checks/rules` |
| Blackbox exporter | Synthetic checks - calls pages like a user | `deploy/charts/checks/values.yaml` |
| Grafana | Dashboards (grafana.com presets + Known bugs) & logs | `cluster/platform/kube-prometheus-stack.yaml` |
| Loki + Fluent Bit | Logs: collect, store, alert | `cluster/platform/loki.yaml`, `fluent-bit.yaml` |
| Alertmanager | Alerts -> Telegram (prod, critical) | `cluster/telegram` |
| Argo CD | GitOps: `prod` = branch `main` | `deploy/argocd` |
| SOPS + age | Secrets ENCRYPTED in Git | `.sops.yaml`, key `~/.config/sops/age/keys.txt` |
| lefthook | Lint before commit | `lefthook.yml` |
| GitHub Actions | CI: lint, tests, images, E2E, release | `.github/workflows/ci.yml` |
| Trivy, gitleaks, hadolint, shellcheck, yamllint, actionlint, zizmor | Linters & scanners | `mise run lint` |
| cosign, crane | Sign & push images to GHCR | CI |
| cocogitto | Version from commits, release notes | `cog.toml` |

## Known bugs

Grafana -> **Known bugs (dev)**. Red there = expected. Alerts with label `bug` fire BY DESIGN.

| Bug | Detected by |
|---|---|
| `web-error-handler` - 404 page throws | Synthetic check, stack traces in logs |
| `api-connection-per-request` - DB login per request | DB logins in logs, CPU (`scenario:load`) |
| `api-request-uuid` - field web expects is missing | API contract check |
| `api-no-response` - DB error = API never answers | Logs, API check (`scenario:db-outage`) |
| `deprecated-node-api` | Warning in logs |
| web crashes on empty API response | Container restarts, unit test `test.failing` |
| web without `API_HOST` - every page fails | Page check, 5xx at ingress |
| Vulnerable deps | CI report, Security tab |

## Telegram alerts

1. @BotFather -> `/newbot` -> token
2. `mise run telegram` - paste token, write to bot. Chat id found automatically, token ENCRYPTED
3. Commit `cluster/telegram/secret.enc.yaml` (+ `.sops.yaml`). `mise run prod` turns alerts on

Only CRITICAL alerts of `prod`. BACK UP `~/.config/sops/age/keys.txt` - without it file is unreadable.

## Workflow

- `feat/*`, `fix/*` -> PR to `develop` (squash). `develop` -> `main` = release (merge commit)
- Commits: [Conventional](https://www.conventionalcommits.org), short, Capitalized: `feat: Add X`, `fix(api): Fix Y`
- Release: `mise run release` (or exact: `mise run release 2.0.0`) -> merge PR. CI tags `vX.Y.Z`, images & GitHub Release. Argo CD deploys `main`
