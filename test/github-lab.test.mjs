import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { access, copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { test } from 'node:test';

const scripts = new URL('../scripts/', import.meta.url);
const account = '123456789012';
const prefix = 'northline-test';
const settings = {
  accountId: account,
  prefix,
  provisionRoleArn: `arn:aws:iam::${account}:role/${prefix}-github-infra`,
  hostedZoneId: 'Z0123456789EXAMPLE',
  shopHostname: 'shop.example.com',
  auroraEngineVersion: '16.12',
  githubRepositorySubject: 'owner@1234/repo@5678',
  workloadBoundaryArn: `arn:aws:iam::${account}:policy/${prefix}-workload-boundary`
};
const lab = {
  accountId: account,
  prefix,
  deployRoleArn: `arn:aws:iam::${account}:role/${prefix}-aws-deploy`,
  gameDayRoleArn: `arn:aws:iam::${account}:role/${prefix}-aws-game-day`
};
const key = 'a'.repeat(48);

async function fixture(context) {
  const dir = await mkdtemp(join(tmpdir(), 'northline-actions-'));
  context.after(() => rm(dir, { recursive: true, force: true }));
  const environmentFile = join(dir, 'env');
  const outputFile = join(dir, 'output');
  const calls = join(dir, 'aws.log');
  await writeFile(join(dir, 'aws'), `#!/bin/sh
printf '%s\\n' "$*" >> "$MOCK_AWS_CALLS"
case "$3 $4 $6" in
  's3api head-bucket ${prefix}-${account}-tfstate') ;;
  'ssm get-parameter /${prefix}/lab-config') printf '%s\\n' "$MOCK_LAB_CONFIG" ;;
  'secretsmanager get-secret-value ${prefix}/checkout-code') printf '%s\\n' "$MOCK_CHECKOUT_CODE" ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
  return {
    dir,
    environmentFile,
    outputFile,
    calls,
    run(script, args, environment = {}, source = scripts) {
      return spawnSync('bash', [fileURLToPath(new URL(script, source)), ...args], {
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: dir + delimiter + process.env.PATH,
          GITHUB_ENV: environmentFile,
          GITHUB_OUTPUT: outputFile,
          AWS_LAB_SETTINGS: JSON.stringify(settings),
          LEGACY_LAB_CONFIG_JSON: JSON.stringify(lab),
          MOCK_AWS_CALLS: calls,
          MOCK_LAB_CONFIG: JSON.stringify(lab),
          MOCK_CHECKOUT_CODE: key,
          ...environment
        }
      });
    }
  };
}

test('the IAM setup settings select separate AWS identities for provisioning, deployment, and drills', async context => {
  const run = await fixture(context);
  const cases = [
    ['aws-infra', settings.provisionRoleArn],
    ['aws-deploy', lab.deployRoleArn],
    ['aws-game-day', lab.gameDayRoleArn]
  ];
  for (const [environment, role] of cases) {
    const result = run.run('github-lab.sh', [environment]);
    assert.equal(result.status, 0, result.stderr);
    const outputs = await readFile(run.outputFile, 'utf8');
    assert.ok(outputs.includes(`role_arn=${role}\n`));
  }
  assert.ok((await readFile(run.environmentFile, 'utf8')).includes(`LAB_WORKLOAD_BOUNDARY=${settings.workloadBoundaryArn}\n`));
  await assert.rejects(access(run.calls), { code: 'ENOENT' });
});

test('the IAM setup generator produces matching trust, boundary, settings, and hosted-zone permissions', async context => {
  const run = await fixture(context);
  const output = join(run.dir, 'iam');
  const script = fileURLToPath(new URL('prepare-iam.mjs', scripts));
  const result = spawnSync(process.execPath, [script, output], {
    encoding: 'utf8',
    env: {
      ...process.env,
      AWS_ACCOUNT_ID: account,
      LAB_PREFIX: prefix,
      LAB_HOSTED_ZONE_ID: settings.hostedZoneId,
      LAB_SHOP_HOSTNAME: 'shop.akuphecloud.com',
      LAB_ENGINE_VERSION: '16.12',
      LAB_LEGACY_OIDC_SUBJECT: 'false',
      GITHUB_REPOSITORY: 'owner/repo',
      GITHUB_REPOSITORY_OWNER_ID: '1234',
      GITHUB_REPOSITORY_ID: '5678'
    }
  });
  assert.equal(result.status, 0, result.stderr);
  const files = [
    'AWS_LAB_SETTINGS.json', 'provision-role-trust.json',
    'provision-role-permissions.json', 'workload-boundary.json'
  ];
  const values = await Promise.all(files.map(name => readFile(join(output, name), 'utf8')));
  for (const value of values) assert.doesNotMatch(value, /\$\{/);
  const [generated, trust, policy, boundary] = values.map(value => JSON.parse(value));
  assert.equal(generated.provisionRoleArn, settings.provisionRoleArn);
  assert.equal(generated.workloadBoundaryArn, settings.workloadBoundaryArn);
  assert.equal(generated.shopHostname, 'shop.akuphecloud.com');
  assert.equal(trust.Statement[0].Condition.StringEquals['token.actions.githubusercontent.com:sub'],
    'repo:owner@1234/repo@5678:environment:aws-infra');
  const change = policy.Statement.find(statement => statement.Sid === 'ChangeShopRecords');
  assert.equal(change.Resource, `arn:aws:route53:::hostedzone/${settings.hostedZoneId}`);
  assert.deepEqual(change.Condition['ForAllValues:StringLike']['route53:ChangeResourceRecordSetsNormalizedRecordNames'],
    ['shop.akuphecloud.com', '*.shop.akuphecloud.com']);
  const createRoles = policy.Statement.find(statement => statement.Sid === 'CreateBoundedWorkloadRoles');
  assert.equal(createRoles.Condition.StringEquals['iam:PermissionsBoundary'], generated.workloadBoundaryArn);
  assert.ok(boundary.Statement.some(statement => statement.Sid === 'ReadLabSettings'));
  const identity = run.run('github-lab.sh', ['aws-infra'], { AWS_LAB_SETTINGS: JSON.stringify(generated) });
  assert.equal(identity.status, 0, identity.stderr);
});

test('managed deployment loads settings and the checkout code from AWS and masks the code', async context => {
  const run = await fixture(context);
  const result = run.run('github-lab.sh', ['runtime'], {
    LAB_SETTINGS_MODE: 'managed', LAB_ACCOUNT_ID: account, LAB_PREFIX: prefix
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, `::add-mask::${key}\n`);
  const exported = await readFile(run.environmentFile, 'utf8');
  assert.equal(exported, `LAB_CONFIG_JSON=${JSON.stringify(lab)}\nLAB_WRITE_KEY=${key}\n`);
  assert.match(await readFile(run.calls, 'utf8'), /ssm get-parameter .*\/lab-config/);
});

test('an existing lab can still deploy using its GitHub variable and environment secret', async context => {
  const run = await fixture(context);
  const identity = run.run('github-lab.sh', ['aws-deploy'], { AWS_LAB_SETTINGS: '' });
  assert.equal(identity.status, 0, identity.stderr);
  const runtime = run.run('github-lab.sh', ['runtime'], {
    LAB_SETTINGS_MODE: 'legacy', LAB_ACCOUNT_ID: account, LAB_PREFIX: prefix,
    LEGACY_LAB_WRITE_KEY: 'existing-checkout-code'
  });
  assert.equal(runtime.status, 0, runtime.stderr);
  assert.match(await readFile(run.environmentFile, 'utf8'), /LAB_WRITE_KEY=existing-checkout-code/);
  await assert.rejects(access(run.calls), { code: 'ENOENT' });
});

test('destroy requires explicit workflow confirmation before accessing AWS', async context => {
  const run = await fixture(context);
  const result = run.run('provision-lab.sh', ['destroy'], { CONFIRM_DESTROY: 'false' });
  assert.equal(result.status, 2, result.stderr);
  assert.match(result.stderr, /Select the destroy confirmation/);
  await assert.rejects(access(run.calls), { code: 'ENOENT' });
});

test('confirmed teardown preserves a provider created by the earlier Terraform configuration', async context => {
  const run = await fixture(context);
  const workScripts = join(run.dir, 'scripts');
  const trace = join(run.dir, 'terraform.log');
  await mkdir(workScripts);
  await copyFile(new URL('provision-lab.sh', scripts), join(workScripts, 'provision-lab.sh'));
  await writeFile(join(workScripts, 'package-probe.sh'), '#!/bin/sh\nexit 0\n', { mode: 0o755 });
  await writeFile(join(run.dir, 'terraform'), `#!/bin/sh
printf '%s\\n' "$*" >> "$TRACE"
if [ "$2 $3" = 'state list' ]; then
  printf '%s\\n' 'aws_iam_openid_connect_provider.github[0]'
fi
`, { mode: 0o755 });
  await writeFile(join(workScripts, 'tf.sh'), `#!/bin/sh
printf '%s %s\\n' "$TF_VAR_create_github_oidc_provider" "$*" >> "$TRACE"
`, { mode: 0o755 });

  const result = run.run('provision-lab.sh', ['destroy'], {
    TRACE: trace, CONFIRM_DESTROY: 'true', LAB_ACCOUNT_ID: account, LAB_PREFIX: prefix,
    LAB_HOSTED_ZONE_ID: settings.hostedZoneId, LAB_SHOP_HOSTNAME: settings.shopHostname,
    LAB_ENGINE_VERSION: settings.auroraEngineVersion, LAB_GITHUB_SUBJECT: settings.githubRepositorySubject,
    LAB_WORKLOAD_BOUNDARY: settings.workloadBoundaryArn
  }, pathToFileURL(workScripts + '/'));
  assert.equal(result.status, 0, result.stderr);
  const commands = await readFile(trace, 'utf8');
  assert.match(commands, /state rm .*aws_iam_openid_connect_provider\.github\[0\]\nfalse plan .* -destroy\nfalse apply /);
});
