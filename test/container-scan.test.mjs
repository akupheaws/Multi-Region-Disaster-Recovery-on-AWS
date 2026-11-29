import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { access, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const scripts = new URL('../scripts/', import.meta.url);
const storefrontId = 'sha256:' + 'a'.repeat(64);
const checkoutId = 'sha256:' + 'b'.repeat(64);
const storefrontConfig = 'sha256:' + 'c'.repeat(64);
const checkoutConfig = 'sha256:' + 'd'.repeat(64);
const releaseTag = 'test-release';

async function fixture(t, fixedVersion) {
  const dir = await mkdtemp(join(tmpdir(), 'northline-scan-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const reports = join(dir, 'reports');
  const awsMarker = join(dir, 'aws-called');
  await writeFile(join(dir, 'aws'), '#!/bin/sh\ntouch "$AWS_MARKER"\nexit 1\n', { mode: 0o755 });
  await writeFile(join(dir, 'docker'), `#!/usr/bin/env node
const { execFileSync } = require("node:child_process");
const { writeFileSync } = require("node:fs");
const { dirname, join } = require("node:path");
const args = process.argv.slice(2);
const service = args.at(-1).includes("storefront") || args.at(-1) === "${storefrontId}" ? "storefront" : "checkout";
const id = service === "storefront" ? "${storefrontId}" : "${checkoutId}";
if (args[0] === "buildx") {
  process.exit(0);
} else if (args[1] === "save") {
  const archive = args[args.indexOf("--output") + 1];
  const dir = dirname(archive);
  const config = service === "storefront" ? "blobs/sha256/${storefrontConfig.slice(7)}" : "${checkoutConfig.slice(7)}.json";
  writeFileSync(join(dir, "manifest.json"), JSON.stringify([{ Config: config }]));
  execFileSync("tar", ["-cf", archive, "-C", dir, "manifest.json"]);
} else if (args[1] === "inspect") {
  console.log(id);
} else if (args[0] === "run") {
  const isStorefront = args[args.indexOf("--input") + 1].includes("storefront");
  console.log(JSON.stringify({
    SchemaVersion: 2,
    ArtifactType: "container_image",
    Metadata: {
      ImageID: isStorefront ? "${storefrontConfig}" : "${checkoutConfig}",
      ImageConfig: {os: "linux", architecture: "amd64"}
    },
    Results: [{
      Class: "os-pkgs",
      Vulnerabilities: isStorefront ? [] : [{
        VulnerabilityID: "TEST-FIXABLE-HIGH", Severity: "HIGH",
        PkgName: "checkout-test", InstalledVersion: "1.0", FixedVersion: process.env.TEST_FIXED_VERSION
      }]
    }]
  }));
} else {
  throw new Error("Unexpected Docker invocation: " + args.join(" "));
}
`, { mode: 0o755 });
  return {
    reports,
    awsMarker,
    run(script, args) {
      return spawnSync('bash', [fileURLToPath(new URL(script, scripts)), ...args], {
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: dir + delimiter + process.env.PATH,
          IMAGE_TAG: releaseTag,
          SCAN_REPORT_DIR: reports,
          LAB_WRITE_KEY: 'test',
          LAB_CONFIG_JSON: JSON.stringify({
            accountId: '123456789012', prefix: 'northline-test', url: 'https://shop.example.com',
            regions: {
              east: { region: 'us-east-1', url: 'https://east.shop.example.com', cluster: 'east' },
              west: { region: 'us-west-2', url: 'https://west.shop.example.com', cluster: 'west' }
            },
            globalDatabase: 'test-global'
          }),
          AWS_MARKER: awsMarker,
          TEST_FIXED_VERSION: fixedVersion
        }
      });
    }
  };
}

test('the scan keeps unfixed findings and records the IDs of both approved images', async t => {
  const lab = await fixture(t, '');
  const outcome = lab.run('build-and-scan-images.sh', [releaseTag, lab.reports]);
  assert.equal(outcome.status, 0, outcome.stderr);
  const manifest = JSON.parse(await readFile(join(lab.reports, 'images.json'), 'utf8'));
  assert.deepEqual(manifest, {
    tag: releaseTag,
    images: {
      storefront: { imageId: storefrontId, configDigest: storefrontConfig },
      checkout: { imageId: checkoutId, configDigest: checkoutConfig }
    }
  });
  const report = JSON.parse(await readFile(join(lab.reports, 'checkout.json'), 'utf8'));
  assert.equal(report.Results[0].Vulnerabilities[0].Severity, 'HIGH');
});

test('a fixable high finding keeps both reports and stops local deployment before AWS access', async t => {
  const lab = await fixture(t, '1.1');
  const outcome = lab.run('deploy.sh', []);
  assert.equal(outcome.status, 1, outcome.stderr);
  assert.match(outcome.stderr, /TEST-FIXABLE-HIGH/);
  await access(join(lab.reports, 'storefront.json'));
  await access(join(lab.reports, 'checkout.json'));
  await assert.rejects(access(join(lab.reports, 'images.json')), { code: 'ENOENT' });
  await assert.rejects(access(lab.awsMarker), { code: 'ENOENT' });
});

test('the release manifest needs matching reports before the deployment touches AWS', async t => {
  const lab = await fixture(t, '');
  const build = lab.run('build-and-scan-images.sh', [releaseTag, lab.reports]);
  assert.equal(build.status, 0, build.stderr);
  await rm(join(lab.reports, 'checkout.json'));

  const outcome = lab.run('deploy.sh', [join(lab.reports, 'images.json')]);
  assert.notEqual(outcome.status, 0);
  assert.match(outcome.stderr, /checkout\.json/);
  await assert.rejects(access(lab.awsMarker), { code: 'ENOENT' });
});
