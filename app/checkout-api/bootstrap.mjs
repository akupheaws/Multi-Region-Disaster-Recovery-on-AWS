import { readFile } from 'node:fs/promises';
import pg from 'pg';
import { databaseConfig } from './db-config.mjs';

const runtimePassword = process.env.CHECKOUT_RUNTIME_PASSWORD;
if (!/^[a-zA-Z0-9]{32,64}$/.test(runtimePassword ?? '')) {
  throw new Error('Use the generated runtime password from the lab secret.');
}
const schema = await readFile(new URL('./schema.sql', import.meta.url), 'utf8');
const client = new pg.Client({ ...databaseConfig(), statement_timeout: 30000, query_timeout: 35000 });

try {
  await client.connect();
  await client.query('BEGIN');
  await client.query("SELECT pg_advisory_xact_lock(hashtextextended('northline-aws-bootstrap', 0))");
  await client.query(schema);
  const { rows } = await client.query(
    "SELECT format('ALTER ROLE checkout_runtime PASSWORD %L', $1::text) AS ddl",
    [runtimePassword]
  );
  await client.query(rows[0].ddl);
  await client.query('COMMIT');
  console.log('Checkout schema, stock, and runtime grants are ready.');
} catch (error) {
  await client.query('ROLLBACK').catch(() => {});
  console.error('Checkout schema initialization failed.', error.code ?? 'connection_error');
  process.exitCode = 1;
} finally {
  await client.end();
}
