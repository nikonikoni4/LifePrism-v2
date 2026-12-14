---
date: 2026-12-14
title: SQLite 提交阶段失败或嵌套事务整事务回滚后连接残留脏状态并允许意外自动提交
module: db
severity: P0
kind: bug
status: fixed
arch_signal: implementation
verification: hardened
---

# SQLite 提交阶段失败或嵌套事务整事务回滚后连接残留脏状态并允许意外自动提交

## 1. 现象与触发条件
- **复现证据（2026-12-14 架构审查，基线 `fefcc93`，内存库与临时文件库隔离实测）**：
  1. **提交阶段失败场景**：创建带延迟外键（`DEFERRABLE INITIALLY DEFERRED`）的测试表，在 `Database.transaction()` 内插入无父记录的行并调用 `next_sync_seq()` 分配序号；约束检查在 `COMMIT` 阶段失败并抛错。退出上下文后连接 `in_transaction` 仍为真，同一连接后续读取到未提交的脏序号 `1`，下一次写入事务报错 `cannot start a transaction within a transaction`（连接彻底卡死）。
  2. **嵌套事务触发整事务回滚场景**：在嵌套 `Database.transaction()` 中执行 `INSERT OR ROLLBACK` 触发 SQLite 撤销整个外层事务；外层捕获异常后继续通过持有的连接写入，由于底层连接处于 `isolation_level=None` 自动提交模式且 `in_transaction` 已变为假，后续写入立即自动提交；即使外层最终抛错，该意外写入也未被撤销。

## 2. 根因与架构体检
- **直接原因**：
  - `Database.transaction()` 将 `COMMIT` 放在 `else` 分支而非受回滚保护的 `try` 块中，提交失败绕过 `ROLLBACK`，而 `finally` 又无条件将 `_tx_depth` 归零，造成 Python 状态机与 SQLite 实际事务状态脱节。
  - `Database.transaction()` 直接暴露裸自动提交连接且未在事务中途丢失时中止当前工作单元并锁死底层连接写路径，导致外层捕获异常后仍可在已失效事务中触发自动提交。
- **架构体检**：
  - 属于 **`implementation`（基础设施事务封装状态机不完备）**。当前业务迁移虽未启用延迟外键，但 `Database` 是全仓库所有仓储与同步存储共用的基础设施原语，必须保证在提交失败、清理失败及嵌套整事务回滚时都不泄漏脏读、不卡死连接、不发生意外自动提交。

## 3. 确定性验证转化评估
- **建议验证手段**：`property-state-machine`
- **思路 / 缺口说明 / 不可验证理由**：在 `test_database.py` 补充内存库与临时文件库隔离测试，覆盖延迟外键 `COMMIT` 失败、回滚清理失败导致连接停用、以及嵌套/直接 `INSERT OR ROLLBACK` 后外层捕获异常并尝试通过已持有连接、预创建游标、`next_sync_seq()` 或嵌套事务继续写入与正常退出的场景，断言零脏读、序号不前进、零意外自动提交、清理成功后下一次独立写入正常。
- **落地位置**：`backend/tests/integration/test_database.py`（覆盖内存库与文件库延迟外键 `COMMIT` 失败、嵌套与同层 `INSERT OR ROLLBACK` / 手动 `ROLLBACK` 全部逃逸路径防自动提交、嵌套 `SAVEPOINT` 清理失败毒化外层、`ROLLBACK` 清理失败停用连接、嵌套 `db.read()` 外层失活检测与读清理失败停用、脱管连接防误用）

## 4. 处理方案与复查条件
- **当前处理**：已于 2026-12-14 修复并完成全量回归（Ruff check + format、Pyright strict 0 错误 0 警告、pytest 86/86 通过）：
  1. 在 `backend/src/lifeprism/infra/db/database.py` 中引入 `_ManagedConnection(sqlite3.Connection)`、`_ManagedCursor(sqlite3.Cursor)` 与 `_TransactionGuard`，并在 `backend/src/lifeprism/infra/db/__init__.py` 导出 `TransactionAbortedError` 与 `DatabaseConnectionInvalidatedError`。
  2. 将 `Database.transaction()` 与 `migrator.py` 中的 `COMMIT` 移入 `try` 回滚保护范围；提交失败按 `in_transaction` 回滚并校验干净退出，清理失败时永久关闭并停用连接。
  3. 嵌套或同层事务中途失活时立即激活双层防自动提交保护（Python 侧受管连接/游标拦截 + SQLite C 引擎层 `PRAGMA query_only = ON` 与 `set_authorizer(SQLITE_DENY)`），同时不遮蔽原始 `IntegrityError`，并禁止外层吞异常后静默提交或脱管复用连接。
- **复查触发条件**：若未来引入多连接池、异步驱动或扩展新的 `Database` 底层原语，需确保沿用同等提交期回滚与失活防自动提交契约。
