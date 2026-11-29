# syntax=docker/dockerfile:1
FROM node:22-bookworm-slim AS node-build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends ca-certificates libatomic1 libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 1000 node \
    && useradd --uid 1000 --gid node --create-home --no-log-init node
COPY --from=node-build /usr/local/bin/node /usr/local/bin/node
WORKDIR /app
COPY --from=node-build /app/node_modules ./node_modules
ADD --chmod=0644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /app/rds-ca.pem
COPY bootstrap.mjs db-config.mjs order.mjs postgres-store.mjs schema.sql server.mjs ./
USER node
EXPOSE 8080
CMD ["node", "server.mjs"]
