# Unified cross-platform task entrypoints (Windows & macOS)
set windows-shell := ["pwsh", "-NoLogo", "-NoProfile", "-Command"]

default:
    @just --list

# Fast incremental verification (lint + typecheck + affected tests)
check-changed:
    @echo "[scaffold] check-changed is not wired yet; hook backend/desktop/ios checks as modules are initialized."

# Full repository verification
check-all:
    @echo "[scaffold] check-all is not wired yet; hook full suites as modules are initialized."

# Start local Windows development environment against isolated .local/ data
dev:
    @echo "[scaffold] dev runner is not wired yet."

# Seed clean isolated development database in .local/
seed-dev:
    @echo "[scaffold] seed-dev is not wired yet."
