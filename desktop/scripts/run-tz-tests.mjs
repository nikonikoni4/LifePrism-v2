import { spawnSync } from 'node:child_process';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const DESKTOP_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const TIMEZONES = ['Asia/Shanghai', 'America/New_York', 'UTC'];
const TARGET_TESTS = [
  'tests/unit/time.test.ts',
  'tests/unit/diaryStats.test.ts',
  'tests/unit/moodStats.test.ts',
  'tests/unit/activityTimeline.test.ts',
  'tests/unit/customRecords.test.ts',
  'tests/unit/recentTimeline.test.ts',
  'tests/components/TimeConsistency.test.tsx',
];

const vitestBin = resolve(DESKTOP_ROOT, 'node_modules', 'vitest', 'vitest.mjs');

for (const tz of TIMEZONES) {
  console.log(`\n[test:tz] Running time-sensitive suite with TZ=${tz}`);
  const result = spawnSync(process.execPath, [vitestBin, 'run', ...TARGET_TESTS], {
    cwd: DESKTOP_ROOT,
    env: { ...process.env, TZ: tz },
    stdio: 'inherit',
  });
  if (result.status !== 0) {
    console.error(`[test:tz] Failed under TZ=${tz} (exit code ${result.status ?? 1})`);
    process.exit(result.status ?? 1);
  }
}

console.log(`\n[test:tz] All ${TIMEZONES.length} timezone matrices passed: ${TIMEZONES.join(', ')}`);
