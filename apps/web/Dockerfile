# Multi-stage build - one Dockerfile for production and for the local dev loop
#
#   docker build .                # production image (last stage)
#   docker build --target dev .   # dev loop: source synced by Skaffold, node restarts on change

# ==================== BASE ==================== #
# Base image - tag for humans, digest for reproducible builds (updated by Renovate)
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS base
WORKDIR /usr/src/app
# Same as production: dev must behave like prod (error pages, view caching)
ENV NODE_ENV=production
# tini - init as PID 1: forwards SIGTERM to node (PID 1 ignores signals without handler)
RUN apk add --no-cache tini
COPY package*.json ./
ENV PORT=4000 \
    API_HOST=
EXPOSE 4000
ENTRYPOINT ["/sbin/tini", "--"]

# ==================== DEV ===================== #
# Local dev loop (skaffold dev): Skaffold copies changed files into src/, then writes the trigger file,
# node restarts. Why not "node --watch-path=./src": Skaffold replaces files (new inode) and Node's watcher
# loses them after the first change. The trigger file is written in place - its inode never changes.
FROM base AS dev
RUN npm ci --omit=dev && npm cache clean --force
# Source is owned by the app user - file sync writes into it (production: read-only, owned by root)
COPY --chown=10001:10001 src ./src
USER 10001:10001
CMD ["sh", "-c", "mkdir -p /tmp/dev-loop && touch /tmp/dev-loop/restart && exec node --watch-path=/tmp/dev-loop ./src/bin/www"]

# =================== PROD ===================== #
# Last stage = default target: what CI builds and production runs
FROM base AS prod
# Install exact versions from package-lock.json (production only),
# then remove package managers (npm, yarn, corepack) - not needed at runtime, less CVEs
RUN npm ci --omit=dev && \
    npm cache clean --force && \
    rm -rf /usr/local/lib/node_modules /opt/yarn-* \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
           /usr/local/bin/yarn /usr/local/bin/yarnpkg /root/.npm
COPY src ./src
# Non-root high UID (no overlap with host users), files stay owned by root = read-only for the app
USER 10001:10001
# node directly (not npm) - stops on SIGTERM from tini on pod shutdown
CMD ["node", "./src/bin/www"]
