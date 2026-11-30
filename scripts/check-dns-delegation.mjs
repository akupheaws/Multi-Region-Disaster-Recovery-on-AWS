import { Resolver } from 'node:dns/promises';

let raw = '';
for await (const chunk of process.stdin.setEncoding('utf8')) raw += chunk;
const { HostedZone, DelegationSet } = JSON.parse(raw);
const hostname = process.argv[2];
const normalize = name => name.toLowerCase().replace(/\.$/, '');
const zone = normalize(HostedZone.Name);
if (HostedZone.Config?.PrivateZone !== false || (hostname !== zone && !hostname?.endsWith('.' + zone))) {
  throw new Error(`Use a public Route 53 zone that serves ${hostname}.`);
}

const expected = DelegationSet?.NameServers?.map(normalize).sort() ?? [];
const resolver = new Resolver({ timeout: 2500, tries: 2 });
const nameservers = await resolver.resolveNs(zone).catch(() => []);
const actual = nameservers.map(normalize).sort();
if (expected.length === 0 || JSON.stringify(actual) !== JSON.stringify(expected)) {
  console.error(`Public DNS does not yet delegate ${zone} to the selected Route 53 zone.`);
  console.error(`Expected nameservers: ${expected.join(', ') || 'none returned by Route 53'}`);
  console.error(`Public answer: ${actual.join(', ') || 'no NS answer'}`);
  process.exitCode = 1;
} else {
  console.log(`Public DNS delegation verified for ${zone}.`);
}
