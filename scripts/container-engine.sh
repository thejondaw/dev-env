#!/usr/bin/env bash
# Container engine for k3d & Skaffold - sourced by mise ([env] in .mise.toml) when you enter the directory.
#
# Both tools talk to the Docker API:
#   Docker          - /var/run/docker.sock, nothing to do
#   rootless Podman - the API is served on a user socket: point DOCKER_HOST to it
#                     (enable once: systemctl --user enable --now podman.socket)
#
# A DOCKER_HOST you set yourself always wins.

if [ -z "${DOCKER_HOST:-}" ] && [ ! -S /var/run/docker.sock ]; then
  podman_sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"
  if [ -S "$podman_sock" ]; then
    export DOCKER_HOST="unix://${podman_sock}"
  fi
fi

# k3d mounts the engine socket into its helper container - default path is /var/run/docker.sock
if [ -z "${DOCKER_SOCK:-}" ] && [[ "${DOCKER_HOST:-}" == unix://* ]]; then
  export DOCKER_SOCK="${DOCKER_HOST#unix://}"
fi
