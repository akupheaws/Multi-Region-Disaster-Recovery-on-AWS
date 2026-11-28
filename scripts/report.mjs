import { readFile } from 'node:fs/promises';

const [file, scenario, incident, region, writerObservedAt] = process.argv.slice(2);
const start = Date.parse(incident);
const writerTime = writerObservedAt ? Date.parse(writerObservedAt) : start;
if (!file || !scenario || !region || !Number.isFinite(start) || !Number.isFinite(writerTime)) {
  throw new Error('Usage: node scripts/report.mjs LEDGER SCENARIO FAULT_TIME EXPECTED_REGION [WRITER_OBSERVED_AT]');
}

const samples = (await readFile(file, 'utf8')).trim().split('\n').filter(Boolean).map(line => JSON.parse(line));
const afterFault = stamp => Date.parse(stamp) >= start;
const browse = samples.find(({ browse }) =>
  browse?.status === 200 && browse.region === region && afterFault(browse.observedAt)
);
const order = samples.find(({ checkout }) =>
  checkout?.acknowledged && checkout.acceptedRegion === region && afterFault(checkout.recordedAt) &&
  Date.parse(checkout.completedAt) >= writerTime
);
const seconds = stamp => stamp ? (Date.parse(stamp) - start) / 1000 : null;
const browsingSeconds = seconds(browse?.browse.observedAt);
const checkoutSeconds = seconds(order?.checkout.completedAt);
console.log(JSON.stringify({
  scenario,
  faultAt: incident,
  servingRegion: region,
  writerObservedAt: writerObservedAt ?? null,
  firstBrowseAt: browse?.browse.observedAt ?? null,
  firstOrderAt: order?.checkout.completedAt ?? null,
  firstOrderId: order?.checkout.id ?? null,
  browsingSeconds,
  checkoutSeconds,
  browseTargetSeconds: 120,
  checkoutTargetSeconds: 300,
  browseMet: browsingSeconds !== null && browsingSeconds <= 120,
  checkoutMet: checkoutSeconds !== null && checkoutSeconds <= 300
}, null, 2));
if (browsingSeconds === null || checkoutSeconds === null) process.exitCode = 1;
