import { appendFile, mkdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

function requireMatch(value, pattern, label) {
  if (typeof value !== 'string' || /\s/u.test(value) || !pattern.test(value)) {
    throw new Error(`Invalid ${label}.`);
  }
  return value;
}

const target = process.argv[2];
if (!target) throw new Error('Specify an output directory for the IAM files.');

const accountId = requireMatch(process.env.AWS_ACCOUNT_ID, /^[0-9]{12}$/, 'AWS account ID');
const prefix = requireMatch(process.env.LAB_PREFIX ?? 'northline-aws', /^[a-z][a-z0-9-]{2,15}[a-z0-9]$/, 'lab prefix');
const hostedZoneId = requireMatch(process.env.LAB_HOSTED_ZONE_ID, /^Z[A-Z0-9]+$/, 'Route 53 hosted-zone ID');
const shopHostname = requireMatch(process.env.LAB_SHOP_HOSTNAME, /^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/, 'shop hostname');
const auroraEngineVersion = requireMatch(process.env.LAB_ENGINE_VERSION ?? '16.12', /^16\.[0-9]+(\.[0-9]+)?$/, 'Aurora PostgreSQL version');

const repository = requireMatch(process.env.GITHUB_REPOSITORY, /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/, 'GitHub repository');
const [owner, repo] = repository.split('/');
let githubRepositorySubject = repository;
if (process.env.LAB_LEGACY_OIDC_SUBJECT !== 'true') {
  const ownerId = requireMatch(process.env.GITHUB_REPOSITORY_OWNER_ID, /^[0-9]+$/, 'GitHub owner ID');
  const repoId = requireMatch(process.env.GITHUB_REPOSITORY_ID, /^[0-9]+$/, 'GitHub repository ID');
  githubRepositorySubject = `${owner}@${ownerId}/${repo}@${repoId}`;
}

const provisionRoleName = `${prefix}-github-infra`;
const boundaryName = `${prefix}-workload-boundary`;
const iam = `arn:aws:iam::${accountId}`;
const provisionRoleArn = `${iam}:role/${provisionRoleName}`;
const workloadBoundaryArn = `${iam}:policy/${boundaryName}`;
const issuer = 'token.actions.githubusercontent.com';
const version = '2012-10-17';

const trustPolicy = {
  Version: version,
  Statement: [{
    Effect: 'Allow',
    Principal: { Federated: `${iam}:oidc-provider/${issuer}` },
    Action: 'sts:AssumeRoleWithWebIdentity',
    Condition: {
      StringEquals: {
        [`${issuer}:aud`]: 'sts.amazonaws.com',
        [`${issuer}:sub`]: `repo:${githubRepositorySubject}:environment:aws-infra`
      }
    }
  }]
};
const settings = {
  provisionRoleArn, accountId, prefix, hostedZoneId, shopHostname, auroraEngineVersion,
  githubRepositorySubject, workloadBoundaryArn
};
const variables = {
  AWS_ACCOUNT_ID: accountId,
  LAB_PREFIX: prefix,
  LAB_HOSTED_ZONE_ID: hostedZoneId,
  LAB_SHOP_HOSTNAME: shopHostname,
  WORKLOAD_BOUNDARY_ARN: workloadBoundaryArn
};
async function loadPolicy(name) {
  const path = new URL(`../infra/iam/${name}.json`, import.meta.url);
  const template = await readFile(path, 'utf8');
  return JSON.parse(template.replace(/\$\{([A-Z_]+)\}/g, (_, token) => {
    if (!Object.hasOwn(variables, token)) throw new Error(`Unknown IAM policy variable ${token}.`);
    return variables[token];
  }));
}

const [boundary, permissions] = await Promise.all([
  loadPolicy('workload-boundary'),
  loadPolicy('provision-role-permissions')
]);
await mkdir(target, { recursive: true });
await Promise.all(Object.entries({
  'workload-boundary.json': boundary,
  'provision-role-trust.json': trustPolicy,
  'provision-role-permissions.json': permissions,
  'AWS_LAB_SETTINGS.json': settings
}).map(([name, value]) => writeFile(join(target, name), JSON.stringify(value, null, 2) + '\n')));

if (process.env.GITHUB_STEP_SUMMARY) {
  await appendFile(process.env.GITHUB_STEP_SUMMARY, [
    '## Manual IAM setup',
    '',
    'Download **northline-iam-setup** from this run.',
    '',
    `1. In IAM, add or reuse the OpenID Connect provider \`https://${issuer}\` with audience \`sts.amazonaws.com\`.`,
    `2. Create the managed policy \`${boundaryName}\` from \`workload-boundary.json\`.`,
    `3. Create the role \`${provisionRoleName}\` with \`provision-role-trust.json\`. Add \`provision-role-permissions.json\` as an inline policy and set its maximum session duration to **2 hours**.`,
    '4. Create the GitHub repository variable `AWS_LAB_SETTINGS` with the contents of `AWS_LAB_SETTINGS.json`.',
    '',
    'Create the `aws-infra`, `aws-deploy`, and `aws-game-day` GitHub environments for `main` before provisioning.',
    ''
  ].join('\n'));
}
