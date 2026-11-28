import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { test } from 'node:test';
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { databaseConfig } from '../app/checkout-api/db-config.mjs';
import { postgresStore } from '../app/checkout-api/postgres-store.mjs';

const tested = process.env.LAB_TEST_POSTGRES === '1';
const require = createRequire(new URL('../app/checkout-api/package.json', import.meta.url));

test('PostgreSQL checkout is atomic, idempotent across Regions, and ready only on a writer', { skip: !tested }, async t => {
  const { Client } = require('pg');
  const admin = new Client(databaseConfig());
  await admin.connect();
  t.after(() => admin.end());
  const runtime = { ...databaseConfig(), user: 'checkout_runtime', password: process.env.CHECKOUT_RUNTIME_PASSWORD };
  const east = postgresStore(runtime, 'us-east-1');
  const west = postgresStore(runtime, 'us-west-2');
  t.after(() => Promise.all([east.close(), west.close()]));
  const runtimeSql = new Client(runtime);
  await runtimeSql.connect();
  t.after(() => runtimeSql.end());
  const stock = async sku => (await admin.query('SELECT stock FROM checkout.inventory WHERE sku=$1', [sku])).rows[0].stock;

  assert.equal(await east.ready(), true);
  await assert.rejects(runtimeSql.query('SELECT * FROM checkout.orders'), { code: '42501' });
  const before = await stock('arc-mouse');
  const order = { id: randomUUID(), items: [{ sku: 'arc-mouse', quantity: 2 }, { sku: 'link-dock', quantity: 1 }] };

  const receipts = await Promise.all([east.place(order), west.place(order), east.place(order), west.place(order)]);
  assert.equal(receipts.filter(value => !value.replay).length, 1);
  receipts.forEach(value => assert.deepEqual(value.order, receipts[0].order));
  assert.equal(await stock('arc-mouse'), before - 2);
  assert.deepEqual(await west.get(order.id), receipts[0].order);

  await assert.rejects(east.place({ ...order, items: [{ sku: 'arc-mouse', quantity: 1 }] }), { code: 'order_conflict' });
  const invalid = { id: randomUUID(), items: [{ sku: 'arc-mouse', quantity: 1 }, { sku: 'zz-unknown', quantity: 1 }] };
  await assert.rejects(west.place(invalid), { code: 'out_of_stock' });
  assert.equal(await stock('arc-mouse'), before - 2);
  assert.equal(await east.get(invalid.id), null);

  const readOnly = postgresStore({ ...runtime, options: '-c default_transaction_read_only=on' }, 'us-west-2');
  t.after(() => readOnly.close());
  assert.equal(await readOnly.ready(), false);
  await assert.rejects(readOnly.get(order.id), { code: '25006' });

  const bootstrap = spawnSync(process.execPath, ['app/checkout-api/bootstrap.mjs'], { encoding: 'utf8' });
  assert.equal(bootstrap.status, 0, bootstrap.stderr);
  assert.deepEqual(await east.get(order.id), receipts[0].order);
  assert.equal(await stock('arc-mouse'), before - 2);
});
