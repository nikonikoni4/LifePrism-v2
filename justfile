# Unified cross-platform task entrypoints (Windows & macOS)
set windows-shell := ["pwsh", "-NoLogo", "-NoProfile", "-Command"]

default:
    @just --list

# Fast incremental verification (backend lint/typecheck + desktop typecheck/lint/boundaries)
check-changed:
    uv --directory packages/myagent run ruff check .
    uv --directory packages/myagent run ruff format --check .
    uv --directory backend run ruff check .
    uv --directory backend run ruff format --check .
    uv --directory backend run pyright
    pnpm --dir desktop run typecheck
    pnpm --dir desktop run lint
    pnpm --dir desktop run test:boundaries

pytest:
    uv --directory backend run pytest -q

desktop-check:
    pnpm --dir desktop run check

# Verify tracked Local API OpenAPI contract and generated desktop TS types match FastAPI deterministically
openapi-check:
    uv --directory backend run python ../scripts/export_local_openapi.py --check
    pnpm --dir desktop run gen:api:check

# Regenerate contracts/local-api.openapi.json and desktop TypeScript contract types
openapi-sync:
    uv --directory backend run python ../scripts/export_local_openapi.py
    pnpm --dir desktop run gen:api

# Full repository verification (backend + OpenAPI contract + desktop tests & build)
check-all:
    uv --directory packages/myagent run ruff check .
    uv --directory packages/myagent run ruff format --check .
    uv --directory packages/myagent run pytest -q
    uv --directory backend run ruff check .
    uv --directory backend run ruff format --check .
    uv --directory backend run pyright
    uv --directory backend run pytest -v
    uv --directory backend run python ../scripts/export_local_openapi.py --check
    pnpm --dir desktop run gen:api:check
    pnpm --dir desktop run typecheck
    pnpm --dir desktop run lint
    pnpm --dir desktop run test
    pnpm --dir desktop run test:tz
    pnpm --dir desktop run build

# Start local Windows development environment against isolated .local/ data
dev:
    pnpm --dir desktop run dev

# Seed clean isolated development database in .local/
seed-dev:
    @echo "[scaffold] seed-dev is not wired yet."
