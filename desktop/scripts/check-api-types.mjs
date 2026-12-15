import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const desktopRoot = resolve(import.meta.dirname, '..');
const openApiRelPath = '../contracts/local-api.openapi.json';
const generatedPath = resolve(desktopRoot, 'bridge', 'generated', 'local-api.d.ts');
const cliPath = resolve(desktopRoot, 'node_modules', 'openapi-typescript', 'bin', 'cli.js');

function normalizeLf(text) {
  return text.replace(/\r\n/g, '\n');
}

const expected = normalizeLf(
  execFileSync(process.execPath, [cliPath, openApiRelPath], {
    cwd: desktopRoot,
    encoding: 'utf-8',
    maxBuffer: 16 * 1024 * 1024,
  }),
);

let actual;
try {
  actual = normalizeLf(readFileSync(generatedPath, 'utf-8'));
} catch {
  console.error(`[gen:api:check] Missing generated file: ${generatedPath}`);
  console.error('Run `just openapi-sync` or `pnpm --dir desktop run gen:api`.');
  process.exit(1);
}

if (actual !== expected) {
  console.error(
    `[gen:api:check] Drift detected between ${openApiRelPath} and ${generatedPath}.`,
  );
  console.error('Run `just openapi-sync` or `pnpm --dir desktop run gen:api` to refresh.');
  process.exit(1);
}

console.log('[gen:api:check] OK: bridge/generated/local-api.d.ts matches contracts/local-api.openapi.json');
