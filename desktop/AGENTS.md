# Desktop (`desktop/`)

Windows desktop client (`Electron` + `electron-vite` + `React 19` + `TypeScript 5.9` + `Tailwind CSS 4`, managed by `pnpm`).

## Local Boundaries

- Strict one-way layering inside `renderer/`: `app -> spaces -> features -> platform -> bridge`, with `shared/` at the bottom. Enforced deterministically by AST tests in `tests/architecture/boundaries.test.ts`.
- Cross-module imports into any `renderer/features/<name>/` MUST go through its public barrel `index.ts` (only `renderer/app/catalog.ts` may import `module.ts`). Zero module-level circular dependencies.
- Only `renderer/platform/bridge.ts` may read `window.lifeprism`. Business-specific platform adapters (`diaryAdapter`, `mediaAdapter`) may only be imported by their owning feature.
- Renderer stays decoupled from raw HTTP, tokens, local filesystem paths, and Electron APIs; Electron `main/` owns the Python backend subprocess (`--watch-stdin`), local HTTP client, `lifeprism-media://` authenticated streaming protocol, OS-encrypted emergency drafts (`safeStorage`), and IPC boundary validation (`zod`).
- Markdown editing uses lightweight pure Markdown (`react-markdown` + `remark-gfm`, safe link/image guards) + partitioned forms (no heavy block editor).
- Reference exemplar for future features: `renderer/features/diary/` + `renderer/features/media/` + `renderer/spaces/mindspace/`.
- Dev/test isolation (fail-closed in `main/pathPolicy.ts`): `pnpm dev` / `just dev` enforces that SQLite/mirror/media and Electron `userData` resolve strictly inside repo `.local/` (never real OS user data), and `LIFEPRISM_TEST_MODE=1` requires explicit isolated temp subdirectories.

## Commands

Run from repo root (or without `--dir desktop` inside `desktop/`):

- Install dependencies: `pnpm --dir desktop install` (if GitHub download of Electron binary stalls on Windows, set `$env:ELECTRON_MIRROR="https://npmmirror.com/mirrors/electron/"` and run `node desktop/node_modules/electron/install.js`)
- Dev server + Electron window: `pnpm --dir desktop run dev` (or `just dev`)
- Production bundle build: `pnpm --dir desktop run build`
- Strict TypeScript check (`node` + `web`): `pnpm --dir desktop run typecheck`
- Lint: `pnpm --dir desktop run lint`
- All tests (architecture + unit + component + real backend E2E): `pnpm --dir desktop run test`
- Architecture boundary test only: `pnpm --dir desktop run test:boundaries`
- Regenerate OpenAPI TypeScript types: `pnpm --dir desktop run gen:api` (or `just openapi-sync`)
- Check OpenAPI TypeScript drift (read-only): `pnpm --dir desktop run gen:api:check` (or `just openapi-check`)
- Combined check (`typecheck` + `lint` + `gen:api:check` + `test`): `pnpm --dir desktop run check`
