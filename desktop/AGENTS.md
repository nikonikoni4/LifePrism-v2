# Desktop (`desktop/`)

Windows desktop client (`Electron` + `React 19` + `TypeScript`, managed by `pnpm`).

## Local Boundaries

- Keep UI components decoupled from raw IPC/HTTP transport details.
- Markdown editing uses lightweight Markdown + partitioned forms (no heavy block editor / multi-template layout engine).
- Desktop owns complex configuration (custom record field structure, window activity rules, external source setup).

## Commands

<!-- Wire exact pnpm / lint / typecheck / test commands once desktop scaffold is initialized. -->
