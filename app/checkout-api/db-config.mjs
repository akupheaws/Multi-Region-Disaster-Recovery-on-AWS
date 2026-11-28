import { readFileSync } from 'node:fs';

export function databaseConfig(env = process.env) {
  const host = env.CHECKOUT_DB_HOST;
  const password = env.CHECKOUT_DB_PASSWORD;
  if (!host || !password) throw new Error('Configure CHECKOUT_DB_HOST and CHECKOUT_DB_PASSWORD.');
  const local = env.CHECKOUT_DB_TLS === '0';
  if (local && !['127.0.0.1', 'localhost', '::1'].includes(host)) {
    throw new Error('Only a loopback test database may use plaintext connections.');
  }
  return {
    host,
    password,
    database: env.CHECKOUT_DB_NAME ?? 'checkout',
    user: env.CHECKOUT_DB_USER ?? 'checkout_runtime',
    port: Number(env.CHECKOUT_DB_PORT ?? 5432),
    ssl: local ? false : {
      ca: readFileSync(env.CHECKOUT_DB_CA ?? new URL('./rds-ca.pem', import.meta.url), 'utf8'),
      rejectUnauthorized: true
    },
    application_name: 'northline-checkout',
    connectionTimeoutMillis: 1600,
    statement_timeout: 4000,
    query_timeout: 5000,
    keepAlive: true
  };
}
