# LifePrism

Personal Memory & Analysis — Windows (`Electron + React 19` + `Python/FastAPI`) & iOS (`SwiftUI`) local-first monorepo.

## Non-Negotiable Guardrails

1. **Never touch real user data**: Real personal data lives outside the repo (OS user data directory). Development uses `.local/` (gitignored); tests MUST use isolated temp/in-memory databases. Refuse to run tests if a resolved path points to real user data.
2. **Never kill processes by broad pattern**: Never run `pkill -f` or kill processes matched by generic names; stop only PIDs you spawned or verified port owners.
3. **Never commit secrets, databases, media, or scratch files**: Keep temporary plans, research notes, and one-off scripts inside `.scratch/` (gitignored).
4. **Plan before coding**: For non-trivial changes or multi-file edits (>3 files), present a concise plan and wait for confirmation before writing code.
5. **Respect settled boundaries**: No cloud business server, no chat Agent runtime coupling, no Git submodules. If a rule here conflicts with the task, state it explicitly and ask before breaking it.

## Verification First

The center of gravity is **verification, not generation**. A task is not done until relevant checks pass:

- Fast incremental check during iteration: `just check-changed`
- Full verification before major milestones: `just check-all`
- Bug fixes require a failing reproduction test first (for logic/data/sync bugs) before applying the fix, then verifying it passes.
- Prefer encoding recurring constraints into linters, type checks, or architecture tests rather than adding prose rules.

## Coding Principles

<!-- Reserved: coding principles to be added later. -->

## Repo Layout & Progressive Routing

Read only the matching doc or local `AGENTS.md` needed for the current task (single-level routing):

| Area | Location / Read First |
| --- | --- |
| System boundaries, layers & invariants | [ARCHITECTURE.md](ARCHITECTURE.md) |
| Product positioning & scope | [docs/product/PRD.md](docs/product/PRD.md) |
| Module boundaries & dual-platform split | [docs/product/模块与内容蓝图.md](docs/product/模块与内容蓝图.md) |
| Custom records, diary & multimedia | [docs/product/记录与多媒体设计.md](docs/product/记录与多媒体设计.md) |
| ACT values & commitments axis | [docs/product/价值与承诺主轴设计.md](docs/product/价值与承诺主轴设计.md) |
| Tech stack & backend architecture | [docs/product/技术选型与后端总体架构.md](docs/product/技术选型与后端总体架构.md) |
| Design roadmap & UI prototype notes | [docs/product/下一阶段设计顺序.md](docs/product/下一阶段设计顺序.md), [docs/product/交互与原型备忘.md](docs/product/交互与原型备忘.md) |
| iOS UI & prototype design guidelines | [docs/product/ui/iOS界面设计规范.md](docs/product/ui/iOS界面设计规范.md) |
| Architecture Decision Records | `docs/adr/` |
| Cross-module invariants & traps | `docs/internals/` |
| Bugs, limitations & tech debt log | `docs/history-bugs/` |
| Agent workflows (record & harden bugs) | `.agents/skills/` (`record-bug`, `harden-from-bugs`) |
| Windows Python backend | [backend/AGENTS.md](backend/AGENTS.md) |
| Windows Electron + React desktop | [desktop/AGENTS.md](desktop/AGENTS.md) |
| iOS SwiftUI client | [ios/AGENTS.md](ios/AGENTS.md) |

## Documentation Hygiene (Diátaxis & Anti-Drift)

- Organize technical docs by **Diátaxis** quadrants—do not mix genres in the same file:
  - **How-to** (`docs/runbooks/`): goal-oriented steps to run, package, or troubleshoot (no long theory).
  - **Explanation** (`ARCHITECTURE.md`, `docs/adr/`, `docs/internals/`): *why* the system is shaped this way, trade-offs, cross-module invariants, and non-obvious traps.
  - **Reference** (code, types, and future `contracts/`): authoritative schemas/APIs kept machine-readable—never duplicate field lists or code mirrors in Markdown.
  - **Product intent** (`docs/product/`): PRD, module blueprints, and design boundaries.
  - **Issue & hardening ledger** (`docs/history-bugs/`): append-only log of bugs, accepted limitations, and deferred debt (tagged by severity, `arch_signal`, and `verification` state); record via `record-bug` and periodically convert into deterministic checks via `harden-from-bugs`.
- Temporary drafts and exploration go in `.scratch/`, never into tracked `docs/`.
