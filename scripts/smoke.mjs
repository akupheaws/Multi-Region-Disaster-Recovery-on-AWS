import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { setTimeout } from 'node:timers/promises';

const [url, expectedRegion, mode = 'order', maxSeconds = '90'] = process.argv.slice(2);
const origin = new URL(url ?? 'http://127.0.0.1:3000');
const duration = Number(maxSeconds);
if (!(origin.protocol === 'https:' || origin.hostname === '127.0.0.1') ||
    !['order', 'browse', 'health'].includes(mode) || !Number.isFinite(duration) || duration <= 0) {
  throw new Error('Use scripts/smoke.mjs URL REGION [order|browse|health] [WAIT_SECONDS].');
}
const headers = { 'content-type': 'application/json', 'x-lab-key': process.env.LAB_WRITE_KEY ?? '', connection: 'close' };
const input = { id: randomUUID(), items: [{ sku: 'arc-mouse', quantity: 1 }, { sku: 'link-dock', quantity: 1 }] };
const deadline = Date.now() + duration * 1000;

async function request(path, options = {}) {
  const response = await fetch(new URL(path, origin), {
    ...options, headers, redirect: 'error', signal: AbortSignal.timeout(9000)
  });
  return { response, payload: await response.json() };
}

async function smoke() {
  if (mode === 'browse') {
    const { response, payload } = await request('/api/catalog');
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('x-storefront-region'), expectedRegion);
    assert.equal(payload.items.length, 6);
    return { at: new Date().toISOString(), region: expectedRegion, catalog: true };
  }

  const { response, payload } = await request('/api/status');
  assert.equal(response.status, 200);
  assert.equal(payload.region, expectedRegion);
  assert.equal(payload.regionalApi && payload.checkoutReady, true);
  if (mode === 'health') return { at: new Date().toISOString(), ...payload };

  const submit = () => request('/api/orders', { method: 'POST', body: JSON.stringify(input) });
  const placed = await submit();
  if (placed.response.status === 403) throw new Error('Lab checkout code was rejected.');
  assert.ok([200, 201].includes(placed.response.status), 'Order HTTP ' + placed.response.status);
  assert.equal(placed.response.headers.get('x-storefront-region'), expectedRegion);
  assert.equal(placed.payload.order?.id, input.id);
  const replay = await submit();
  assert.equal(replay.response.status, 200);
  assert.equal(replay.payload.replay, true);
  assert.deepEqual(replay.payload.order, placed.payload.order);
  const lookup = await request('/api/orders/' + input.id);
  assert.equal(lookup.response.status, 200);
  assert.deepEqual(lookup.payload.order, placed.payload.order);
  return {
    at: new Date().toISOString(),
    servedBy: expectedRegion,
    instance: placed.response.headers.get('x-api-instance'),
    receipt: lookup.payload.order,
    replayedWithoutDuplicate: true
  };
}

let last;
while (Date.now() < deadline) {
  try {
    const result = await smoke();
    console.log(JSON.stringify(result));
    process.exit(0);
  } catch (error) {
    if (error.message === 'Lab checkout code was rejected.') throw error;
    last = error;
    await setTimeout(3000);
  }
}
throw new Error('Verification failed for ' + expectedRegion + '. Last error: ' + last?.message);
