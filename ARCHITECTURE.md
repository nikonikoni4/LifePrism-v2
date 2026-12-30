# LifePrism Architecture

> Diátaxis quadrant: **Explanation** — system boundaries, architectural invariants, and cross-platform design trade-offs.  
> Machine-readable schemas and API wire contracts live in [`contracts/`](contracts/) and are never mirrored by hand in Markdown.

---

## 1. System Positioning & Settled Boundaries

LifePrism is a **local-first, dual-platform (Windows + iOS)** Personal Memory & Analysis system.

1. **Zero Cloud Business Server**: All user data lives locally on each device (SQLite + content-addressed files). Devices synchronize directly over LAN (HTTPS with self-signed TLS leaf SHA-256 pinning + mDNS discovery + QR pairing).
2. **Strict Data Isolation**: Real user data lives in the OS user data directory outside the repository. Development uses `.local/` (gitignored); tests run exclusively against isolated temp / `:memory:` databases enforced by `guard_not_real_user_data`.
3. **Decoupled AI / Agent Boundary**:
   - Deterministic workflows (e.g., Windows activity classification) consume the narrow `lifeprism.infra.llm` port.
   - Conversational Agent runtime (`packages/myagent`) is isolated strictly inside `adapters/agent/`. Neither `contexts/*` nor `infra/*` may import `myagent`.
   - Both Windows and iOS connect directly to user-configured LLM providers (BYOK). Credentials persist only in the OS vault or Keychain. Pairing, business sync, QR codes, logs, chat journals and backups never carry model credentials.
   - The sole exception to device-local use is an explicit, short-lived, one-time import of selected online LLM providers from Windows to a paired iPhone. Including credentials requires a separate sender choice and recipient confirmation over pinned HTTPS. Offers are bound to the pairing and provider revision. Preview, status and acknowledgment never contain keys. Revocation prevents future claims and cannot revoke a key already received. Each device manages its own copy and defaults.

---

## 2. Backend Modular Monolith & Hexagonal Layers

The Windows backend (`backend/src/lifeprism/`) follows a **Modular Monolith + Hexagonal Architecture** whose dependency rules are enforced statically via AST and SQLite metadata tests in [`backend/tests/architecture/test_boundaries.py`](backend/tests/architecture/test_boundaries.py):

```mermaid
flowchart TB
    CLI["cli / runtime"] --> ADP["adapters/{http, sync, agent}"]
    ADP --> BOOT["bootstrap (AppContainer)"]
    BOOT --> CTX["contexts/<ctx>/{domain, application, infra}"]
    BOOT --> INFRA["infra/{db, config, llm, preferences}"]
    CTX --> SHARED["shared (IDs, UTC/HLC, OCC, SyncRow, JCS, Errors)"]
    INFRA --> SHARED
```

### Layer Contracts

- **`shared/`**: Framework-free kernel (canonical 27-char UTC microsecond timestamps, monotonic HLC, RFC 8785 JCS serializer, `SyncRow`, LWW merge, DVV versioning, `ExpectedVersion` OCC primitives, `DomainError` hierarchy).
- **`infra/`**: Technical infrastructure (`Database` with `BEGIN IMMEDIATE` + abort-guard authorizer, versioned checksummed SQL migrations, LLM gateway, OS credential vault, preferences). Never imports upward into `contexts/` or `adapters/`.
- **`contexts/<ctx>/`**:
  - `domain/` & `application/`: Pure business rules and use-case orchestration — zero SQLite, Pydantic, FastAPI, OS/IO, or direct wall-clock calls (all time injected via `ClockPort`).
  - `infra/`: Explicit-SQL repositories and `SqliteSyncTableAdapter` plugins.
  - **Cross-context isolation**: Contexts never import another context's `domain/` or `infra/`. `contexts/sync/` is 100% business-table agnostic (OCP plugin registry wired only in `bootstrap.py`).
- **`adapters/`**: Thin transport shells (`adapters/http/` for loopback Electron Local API, `adapters/sync/` for LAN Sync Host/Transport/TLS/mDNS, `adapters/agent/` for `myagent` session runtime). Peer adapters (`http` vs `sync`) never import each other and never touch SQLite directly.

---

## 3. Dual-Platform Split & Sync Protocol v2

Windows acts as the **LAN Sync Host** (serving HTTPS `/sync/v1/*` with OpenAPI/Swagger disabled on LAN); iOS acts as the **Sync Initiator** against its own local SQLite + SwiftUI hexagonal packages (`ios/Packages/`).

### Core Sync Invariants

1. **Strict Table-Set Parity** ([ADR](docs/adr/2026-12-14-同步表集合严格一致.md)): `GET /sync/v1/hello` exchanges sorted `registered_tables` (19 synced tables in v2). Any mismatch fails fast with `409 SYNC_TABLES_MISMATCH`.
2. **Bounded k-Way Pagination & Resume** ([ADR](docs/adr/2026-12-14-双端同步分页与断点恢复协议.md)): Pulls fix a round `upper_seq` and k-way merge all registered tables strictly by global `sync_seq ASC` under soft (8 MiB) / hard (16 MiB) wire ceilings, advancing peer cursors atomically page by page.
3. **Zero Foreign Keys on Syncable Tables**: Because Sync v2 streams rows strictly by global `sync_seq` across tables, parent updates can carry a higher `sync_seq` than child rows. All syncable tables therefore use **soft references** (enforced by `PRAGMA foreign_key_list` guard in `test_boundaries.py`); physical `FOREIGN KEY` constraints are reserved strictly for local-only tables.
4. **Canonical Hashing & Conflict Resolution**:
   - All `SyncRow` payloads and nested JSON-in-TEXT columns (`fields_json`, `mood_words_json`, `factors_json`) use deterministic **RFC 8785 (JCS)** UTF-8 encoding (`-0.0`/`0.0` → `0`, `1.0` → `1`, unescaped `/`, UTF-8 byte-order keys).
   - `diary` uses **Dotted Version Vectors (DVV) + HLC** with deterministic conflict copies (`diary_conflict_copies`, extra rank `deleted > resolved > unresolved`).
   - All other synced tables use deterministic **LWW** (`updated_at` HLC → tombstone beats active → `updated_by` UTF-8 bytes → JCS SHA-256 hash).
5. **Write-Authority Boundaries**:
   - **Windows-only** (`WINDOWS_ONLY_TABLE` on mobile push): `window_activity`, `activity_categories`, `activity_labels`.
   - **Scoped mobile create-only** (`custom_record_types`): iOS may create brand-new active `manual` types (UUIDv7 PK, `pk != 'quick-note'`, optional initial active fields); modifying or deleting any existing type/schema remains Windows-only (`WINDOWS_ONLY_TABLE`).
   - **Bidirectional**: `diary`, `diary_conflict_copies`, `media_attachments`, `mood_entries`, `mood_words`, `mood_factors`, `core_values`, `value_scenarios`, `value_filaments`, `commitments`, `custom_records` (`manual` source only), `time_blocks`, `habit_facts`, `chat_session_files`, `agent_documents`.
   - **Offline Deleted-Type Tolerance**: If Windows soft-deletes a `custom_record_types` row while iOS offline creates/edits/deletes a `custom_records` entry for it, sync still accepts the entry (validated against the preserved type tombstone) without deadlocking; UI renders it under a read-only deleted-type fallback.
6. **Deterministic Presets**: `mood_words`, `mood_factors`, `core_values`, `value_scenarios`, and `value_filaments` seed identically on both platforms using `SEED_TIMESTAMP = 2000-01-01T00:00:00.000000Z` and `SEED_ACTOR = seed#000000000000`. Windows-owned starter seeds (`custom_record_types` `quick-note`, `activity_categories`) are never seeded on iOS.

---

## 4. Resumable Blobs, Chat Sessions & Agent Preferences

- **Content-Addressed Chunked Transfer**: `/sync/v1/blobs/*` transfers immutable SHA-256 blobs in fixed-offset resumable chunks with pre-read size/offset validation and atomic finalize verification.
- **Disjoint Storage Partitions**: Media attachments (`media_attachments`) and chat session snapshots (`chat_session_files`) share the wire chunk protocol but stay physically isolated on disk (`media/` vs `session/snapshots/`).
- **CQS & Corrupt-Snapshot Isolation**: Read queries (`blobs/missing`, `upload-offset`) are strictly side-effect-free. Session snapshot installation runs only on write/finalize hooks; semantically invalid snapshots are discarded immediately upon finalize failure so they can never poison subsequent sync rounds.
- **Bidirectional JSONL v1 Sessions**: See [`docs/internals/chat-session-sync.md`](docs/internals/chat-session-sync.md). Both Windows (`myagent`) and iOS read and append the portable JSONL v1 event envelope (`contracts/fixtures/chat_session_v1.jsonl`), preserving unmodified event lines byte-for-byte and archiving divergent branches locally under `session/conflicts/`.

- **Shared Agent preferences**: The only replicated workspace document is the user's `AGENTS.md`. Windows reconciles a local file with the database and iOS uses the database directly. Version vectors distinguish concurrent edits from ordinary changes. Only the current document is injected. Model settings, tool permissions, pending approvals and monitoring stay on the device.

---

## 5. Local Concurrency & Security Baseline

- **Local OCC** ([ADR](docs/adr/2026-12-14-本地业务写入乐观并发控制.md)): Editable local resources guard against stale-editor overwrites via `(instance_id, state, sync_seq)` (`ExpectedVersion`) and return an atomic same-transaction `409` conflict snapshot.
- **Transport Security**: LAN Sync mandates HTTPS with pinned leaf certificate DER SHA-256 fingerprint, per-peer Bearer token bound strictly to `peer_instance_id`, sliding-window pairing rate limits, per-route ASGI body limits, and `trust_env=False` on HTTP clients.
- **Local Loopback API**: Binds strictly to loopback (`127.0.0.1`) with per-session Bearer token and Host allowlist.

---

## 6. Machine-Readable Contracts (`contracts/`)

| Artifact | Consumer | Purpose |
| --- | --- | --- |
| `contracts/local-api.openapi.json` | Windows Electron (`desktop/`) | Local `/api/v1/*` OpenAPI spec (checked by `just openapi-check`) |
| `contracts/sync-api.openapi.json` | Windows ↔ iOS | Static LAN `/sync/v1/*` OpenAPI spec + transport/QR/mDNS metadata |
| `contracts/sync-schema.v2.json` | Windows ↔ iOS | Authoritative 19-table schema, types, authority, blob routing & validation rules |
| `contracts/fixtures/presets_v1.json` | Windows ↔ iOS | Shared deterministic preset rows for offline dual-device cold start |
| `contracts/fixtures/sync_canonical_v2.json` | Windows ↔ iOS | RFC 8785 JCS, LWW, and Diary DVV golden vectors |
| `contracts/fixtures/sync_pagination_v2.json` | Windows ↔ iOS | Sync v2 k-way pagination & resume golden vectors |
| `contracts/fixtures/sync_tables_v2.json` | Windows ↔ iOS | Full 19-table row canonicalization, authority, and edge-case golden vectors |
| `contracts/fixtures/time_canonical_v1.json` | Windows ↔ iOS | Canonical UTC / local-date / HLC golden vectors |
| `contracts/fixtures/chat_session_v1.jsonl` | Windows ↔ iOS | Portable `myagent` JSONL v1 conversation fixture |
