# One Dockerfile: prod (default) & dev loop (--target dev)

FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS base
WORKDIR /usr/src/app
ENV NODE_ENV=production
# tini as PID 1 - forwards SIGTERM to node
RUN apk add --no-cache tini
COPY package*.json ./
ENV PORT=4000 \
    API_HOST=
EXPOSE 4000
ENTRYPOINT ["/sbin/tini", "--"]

# Dev: Skaffold syncs src/, then touches trigger file -> node restarts.
# NOT --watch-path=./src: sync replaces files (new inode), watcher loses them
FROM base AS dev
RUN npm ci --omit=dev && npm cache clean --force
COPY --chown=10001:10001 src ./src
USER 10001:10001
CMD ["sh", "-c", "mkdir -p /tmp/dev-loop && touch /tmp/dev-loop/restart && exec node --watch-path=/tmp/dev-loop ./src/bin/www"]

# Prod: last stage = default. Package managers removed - fewer CVEs
FROM base AS prod
RUN npm ci --omit=dev && \
    npm cache clean --force && \
    rm -rf /usr/local/lib/node_modules /opt/yarn-* \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
           /usr/local/bin/yarn /usr/local/bin/yarnpkg /root/.npm
# Files owned by root = read-only for app user
COPY src ./src
USER 10001:10001
CMD ["node", "./src/bin/www"]
