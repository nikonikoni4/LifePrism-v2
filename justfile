# Unified cross-platform task entrypoints (Windows & macOS)
set windows-shell := ["pwsh", "-NoLogo", "-NoProfile", "-Command"]

default:
    @just --list

# Fast incremental verification (backend lint + format + strict typecheck + tests)
check-changed:
    uv --directory backend run ruff check .
    uv --directory backend run ruff format --check .
    uv --directory backend run pyright
    
pytest:
    uv --directory backend run pytest -q

# Full repository verification (hook desktop/ios suites as they are initialized)
check-all:
    uv --directory backend run ruff check .
    uv --directory backend run ruff format --check .
    uv --directory backend run pyright
    uv --directory backend run pytest -v

# Start local Windows development environment against isolated .local/ data
dev:
    @echo "[scaffold] dev runner is not wired yet (awaiting adapters/http entrypoint)."

# Seed clean isolated development database in .local/
seed-dev:
    @echo "[scaffold] seed-dev is not wired yet."
