import { randomUUID } from 'node:crypto';
import { Resolver } from 'node:dns/promises';
import { setTimeout } from 'node:timers/promises';

const origin = new URL(process.argv[2] ?? 'http://127.0.0.1:3000');
const seconds = Number(process.argv[3] ?? 120);
if (!Number.isInteger(seconds) || seconds < 5 || seconds > 7200) {
  throw new Error('Use a duration of 5–7200 seconds.');
}
if (origin.protocol !== 'https:' && origin.hostname !== '127.0.0.1') {
  throw new Error('Use HTTPS for the AWS lab or HTTP on loopback.');
}
const resolver = new Resolver({ timeout: 1400, tries: 1 });
const dnsName = origin.protocol === 'https:' ? origin.hostname : undefined;
const key = process.env.LAB_WRITE_KEY ?? '';
const freshConnections = process.env.LAB_FRESH_CONNECTIONS === '1';
const cutoff = Date.now() + seconds * 1000;
let pending;

async function resolveShop() {
  if (!dnsName) return [];
  const [names, addresses] = await Promise.all([
    resolver.resolveCname(dnsName).catch(() => []),
    resolver.resolve4(dnsName).catch(() => [])
  ]);
  return names.length ? names : addresses;
}

async function probe(path, options = {}) {
  const started = performance.now();
  try {
    const response = await fetch(new URL(path, origin), {
      ...options,
      headers: freshConnections ? { ...options.headers, connection: 'close' } : options.headers,
      signal: AbortSignal.timeout(11000),
      redirect: 'error'
    });
    const payload = await response.json();
    return {
      status: response.status,
      observedAt: new Date().toISOString(),
      latencyMs: Math.round(performance.now() - started),
      region: response.headers.get('x-storefront-region'),
      instance: response.headers.get('x-api-instance'),
      payload
    };
  } catch {
    return { status: 0, latencyMs: Math.round(performance.now() - started) };
  }
}

while (Date.now() < cutoff) {
  const at = new Date().toISOString();
  pending ??= { id: randomUUID(), sku: 'arc-mouse', quantity: 1 };
  const [resolved, browse, checkout] = await Promise.all([
    resolveShop(),
    probe('/api/catalog'),
    probe('/api/orders', {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-lab-key': key },
      body: JSON.stringify(pending)
    })
  ]);
  const acknowledged = (checkout.status === 200 || checkout.status === 201) && checkout.payload?.order?.id === pending.id;
  console.log(JSON.stringify({
    at,
    kind: 'sample',
    resolved,
    browse: { status: browse.status, region: browse.region, latencyMs: browse.latencyMs, observedAt: browse.observedAt },
    checkout: {
      status: checkout.status,
      region: checkout.region,
      instance: checkout.instance,
      latencyMs: checkout.latencyMs,
      id: pending.id,
      acknowledged,
      completedAt: acknowledged ? checkout.observedAt : null,
      acceptedRegion: checkout.payload?.order?.region ?? null,
      recordedAt: checkout.payload?.order?.recordedAt ?? null
    }
  }));
  if (acknowledged || (checkout.status >= 400 && checkout.status < 500)) pending = undefined;
  await setTimeout(2000);
}
