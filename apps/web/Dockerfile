# Base image - tag for humans, digest for reproducible builds (updated by Renovate)
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a
WORKDIR /usr/src/app
ENV NODE_ENV=production
# tini - init as PID 1: forwards SIGTERM to node (PID 1 ignores signals without handler)
RUN apk add --no-cache tini
# Install exact versions from package-lock.json (production only)
COPY package*.json ./
# Then remove package managers (npm, yarn, corepack) - not needed at runtime, less CVEs
RUN npm ci --omit=dev && \
    npm cache clean --force && \
    rm -rf /usr/local/lib/node_modules /opt/yarn-* \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
           /usr/local/bin/yarn /usr/local/bin/yarnpkg /root/.npm
COPY src ./src
ENV PORT=4000 \
    API_HOST=
# Non-root high UID (no overlap with host users), files stay owned by root = read-only for the app
USER 10001:10001
EXPOSE 4000
# node directly (not npm) - stops on SIGTERM from tini on pod shutdown
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "./src/bin/www"]
