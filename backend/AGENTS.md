# Backend (`backend/`)

Windows v2 local backend (`Python` + `FastAPI` + `SQLite`, managed by `uv`).

## Local Boundaries

- Keep pure business logic (`domain` / `application`) decoupled from `FastAPI` and `LLM` adapters.
- Window activity classification workflow calls `LLMProvider` directly; do not couple to a chat Agent runtime.
- Custom record schema mutations happen here only (Windows-authoritative).
- Never point local scripts or tests at real user data; always use temp/in-memory SQLite in tests.
- No global `LazySingleton` module variables, no `import`-time disk/DB side effects, and no generic `db.insert(table, dict)` CRUD base class.

## Commands

Run inside `backend/` (or from repo root via `just check-changed` / `just check-all`):

```pwsh
uv sync --all-groups
uv run ruff check .
uv run ruff format --check .
uv run pyright
uv run pytest -v
```
