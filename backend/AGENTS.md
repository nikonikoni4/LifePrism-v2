# Backend (`backend/`)

Windows v2 local backend (`Python` + `FastAPI` + `SQLite`, managed by `uv`).

## Local Boundaries

- Keep pure business logic (`domain` / `application`) decoupled from `FastAPI` and `LLM` adapters.
- Window activity classification workflow calls `LLMProvider` directly; do not couple to a chat Agent runtime.
- Custom record schema mutations happen here only (Windows-authoritative).
- Never point local scripts or tests at real user data; always use temp/in-memory SQLite in tests.

## Commands

<!-- Wire exact uv / ruff / pyright / pytest commands once backend scaffold is initialized. -->
