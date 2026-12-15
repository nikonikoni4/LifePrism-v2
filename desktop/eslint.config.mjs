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
);
