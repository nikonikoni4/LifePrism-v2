import js from '@eslint/js';
import globals from 'globals';
import tseslint from 'typescript-eslint';

export default tseslint.config(
  {
    ignores: ['out/**', 'dist/**', 'node_modules/**', 'bridge/generated/**'],
  },
  js.configs.recommended,
  ...tseslint.configs.recommended,
  {
    files: [
      'main/**/*.ts',
      'preload/**/*.ts',
      'scripts/**/*.mjs',
      'electron.vite.config.ts',
      'vitest.config.ts',
      'tests/architecture/**/*.ts',
      'tests/main/**/*.ts',
      'tests/integration/**/*.ts',
    ],
    languageOptions: {
      globals: {
        ...globals.node,
      },
    },
  },
  {
    files: [
      'renderer/**/*.ts',
      'renderer/**/*.tsx',
      'tests/unit/**/*.ts',
      'tests/components/**/*.ts',
      'tests/components/**/*.tsx',
      'tests/setup.ts',
    ],
    languageOptions: {
      globals: {
        ...globals.browser,
      },
    },
  },
  {
    rules: {
      '@typescript-eslint/no-unused-vars': [
        'error',
        { argsIgnorePattern: '^_', varsIgnorePattern: '^_' },
      ],
      '@typescript-eslint/no-explicit-any': 'error',
    },
  },
  {
    files: ['renderer/**/*.ts', 'renderer/**/*.tsx'],
    ignores: ['renderer/shared/time.ts'],
    rules: {
      'no-restricted-syntax': [
        'error',
        {
          selector:
            "CallExpression[callee.type='MemberExpression'][callee.property.name=/^(slice|substring|substr)$/][callee.object.type='CallExpression'][callee.object.callee.type='MemberExpression'][callee.object.callee.property.name='toISOString']",
          message:
            'Do not slice .toISOString() (it uses UTC and shifts dates in UTC+8). Use @renderer/shared/time helpers instead.',
        },
        {
          selector:
            "CallExpression[callee.type='MemberExpression'][callee.property.name=/^(slice|substring|substr)$/][callee.object.type='CallExpression'][callee.object.callee.type='MemberExpression'][callee.object.callee.property.name='toTimeString']",
          message:
            'Do not slice .toTimeString() (renders "Invalid " on bad dates). Use formatLocalClock from @renderer/shared/time.',
        },
        {
          selector:
            "CallExpression[callee.type='MemberExpression'][callee.property.name=/^(slice|substring|substr)$/][callee.object.type='MemberExpression'][callee.object.property.name=/(_at|At)$/]",
          message:
            'Do not slice raw UTC *_at/*At timestamp strings directly for display or date grouping. Use @renderer/shared/time helpers instead.',
        },
        {
          selector:
            "CallExpression[callee.type='MemberExpression'][callee.property.name=/^(slice|substring|substr)$/][callee.object.type='Identifier'][callee.object.name=/(_at|At)$/]",
          message:
            'Do not slice raw UTC *_at/*At timestamp strings directly for display or date grouping. Use @renderer/shared/time helpers instead.',
        },
        {
          selector:
            "NewExpression[callee.name='Date'][arguments.length=1][arguments.0.type='Literal'][arguments.0.value=/^\\d{4}-\\d{2}-\\d{2}$/]",
          message:
            'new Date("YYYY-MM-DD") parses as UTC midnight, shifting dates in negative UTC offsets. Use new Date(y, m - 1, d) or @renderer/shared/time.',
        },
        {
          selector:
            "Program > VariableDeclaration NewExpression[callee.type='MemberExpression'][callee.object.name='Intl'][callee.property.name='DateTimeFormat']",
          message:
            'Do not instantiate Intl.DateTimeFormat at module top level (it freezes the startup timezone). Use @renderer/shared/time helpers instead.',
        },
      ],
    },
  },
);
