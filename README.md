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
mise tasks      # list all tasks
mise run test   # unit tests of both applications
```

A container engine - [Podman](https://podman.io) or [Docker](https://docs.docker.com/get-docker/) -
is needed from the local cluster stage on.

<details>
<summary>NixOS</summary>

Prebuilt tool binaries need [nix-ld](https://github.com/nix-community/nix-ld).
mise compiles Node.js from source on NixOS by default - disable it, prebuilt binaries work with nix-ld:

```nix
programs.nix-ld.enable = true;
environment.variables.MISE_NODE_COMPILE = "false";
```

</details>

## Git hooks

Installed automatically when you enter the directory ([lefthook](https://lefthook.dev), config in [`lefthook.yml`](lefthook.yml)).

| Hook | Checks | On failure |
|---|---|---|
| `pre-commit` | secrets (gitleaks), YAML (yamllint), Dockerfiles (hadolint), shell scripts (shellcheck) | **blocks** the commit |
| `pre-commit` | application code (ESLint) | report only |
| `commit-msg` | [Conventional Commits](https://www.conventionalcommits.org) (cocogitto) | **blocks** the commit |
| `pre-push` | unit tests | **blocks** the push |

Hooks give fast feedback on your laptop. CI is the real gate - hooks can be skipped with `--no-verify`.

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

## Stack

| Layer | Tool | Production analog |
|---|---|---|
| Toolchain | mise | CI runner image |
| Git hooks | lefthook | first stage of CI |
| Kubernetes | k3d (k3s in containers) | managed Kubernetes |
| Registry | k3d registry | GHCR |
| Ingress | Traefik | cloud load balancer + ingress |
| Deploy | Helm (one chart, values per environment) | same chart |
| Dev loop | Skaffold + `node --watch` + file sync | - |
| Database | CloudNativePG | managed PostgreSQL |
| Secrets | SOPS + age | Vault / Secrets Manager |
| GitOps | Argo CD (`prod` namespace follows `main`) | Argo CD |
| Observability | Loki + Alloy + Grafana | same stack |
| CI | GitHub Actions | - |

## Roadmap

- [x] 0. Foundation - repository, conventions
- [x] 1. Toolchain - mise
- [x] 2. Local quality gate - lefthook
- [ ] 3. Cluster - k3d, registry, Traefik
- [ ] 4. Dev loop - Helm, Skaffold, CloudNativePG
- [ ] 5. CI - GitHub Actions
- [ ] 6. Bug detection - Loki, Grafana, alerts
- [ ] 7. "Production" - Argo CD, SOPS, releases

## Workflow

- Branches: `main` (production), `develop` (integration), `feat/*`, `fix/*`, `release/*`, `hotfix/*`
- Feature PRs go to `develop` (squash merge), releases go to `main` (merge commit)
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org)
- Versions follow [SemVer](https://semver.org)
