# Backend (`backend/`)

Windows v2 local backend (`Python` + `FastAPI` + `SQLite`, managed by `uv`).

## Local Boundaries

- Keep pure business logic (`domain` / `application`) decoupled from `FastAPI` and `LLM` adapters.
- Window activity classification workflow calls `LLMProvider` directly; do not couple to a chat Agent runtime.
- Existing custom record type/field schema mutations happen here only (Windows-authoritative; mobile sync may only push brand-new active manual types with UUIDv7 PKs).
- Never point local scripts or tests at real user data; always use temp/in-memory SQLite in tests.
- No global `LazySingleton` module variables, no `import`-time disk/DB side effects, and no generic `db.insert(table, dict)` CRUD base class.

## Context Templates & Sync Extension (OCP)

- **Standard context template (`contexts/media/`)**: Most business contexts (`mood`, `habits`, `custom_records`, `values`, etc.) should copy `contexts/media/` — immutable entities, LWW soft-delete, explicit-SQL `SqliteSyncTableAdapter` reusing `shared.merge_lww_row`, registered in `bootstrap.py` with **zero edits to `contexts/sync/`**.
- **Special-case template (`contexts/diary/`)**: Only copy DVV + conflict copies + filesystem mirroring when external plain-text editing and zero-loss text conflict preservation are explicitly required.
- **Media blobs**: Always stream via chunked/resumable `SyncBlobPort` / `SyncTransportPort` primitives (`read_chunk`, `write_chunk`, `finalize_partial`) rather than monolithic `bytes` transfers.

## Commands

Run inside `backend/` (or from repo root via `just check-changed` / `just check-all`):

```pwsh
uv sync --all-groups
uv run ruff check .
uv run ruff format --check .
uv run pyright
uv run pytest -v
```
