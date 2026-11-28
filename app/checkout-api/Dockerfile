# syntax=docker/dockerfile:1
FROM node:22-bookworm-slim
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev
ADD --chmod=0644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /app/rds-ca.pem
COPY bootstrap.mjs db-config.mjs order.mjs postgres-store.mjs schema.sql server.mjs ./
USER node
EXPOSE 8080
CMD ["node", "server.mjs"]
