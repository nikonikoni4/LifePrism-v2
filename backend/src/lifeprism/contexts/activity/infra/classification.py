from __future__ import annotations

import sqlite3
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field, replace
from datetime import timedelta
from typing import Literal, override

from lifeprism.contexts.activity.application.diagnostics import ClassificationItem, ModelCall
from lifeprism.contexts.activity.domain.classification import (
    Category,
    Item,
    Label,
    app_key,
    clean,
    entry_key,
)
from lifeprism.infra.db import BaseSqliteSyncTableAdapter, Database
from lifeprism.infra.preferences import ClassificationSettings
from lifeprism.shared import (
    InstanceId,
    SyncApplyContext,
    SyncPublishItem,
    SyncRole,
    SyncRow,
    TableApplyOutcome,
    ValidationError,
    canonical_json_value,
    format_utc_us,
    hlc_next,
    merge_lww_row,
    parse_utc_us,
    require_identifier,
    require_sqlite_non_neg_int,
    sha256_text,
)

_DEFAULTS = (
    ("work", "工作", "#5B8FF9"),
    ("study", "学习", "#5AD8A6"),
    ("entertainment", "娱乐", "#F6BD16"),
    ("other", "其他", "#E8684A"),
)
PAGE = 100


@dataclass
class Batch:
    tree: dict[str, Category]
    size: int
    items: list[Item] = field(default_factory=list[Item])
    descriptions: dict[str, str] = field(default_factory=dict[str, str])

    outcomes: list[ClassificationItem] = field(default_factory=list[ClassificationItem])
    calls: list[ModelCall] = field(default_factory=list[ModelCall])

    def assigned(
        self,
        key: str,
        label: Label,
        source: Literal["model", "cache"],
        representative: str | None = None,
    ) -> None:
        path = self.tree[label.category_id].name
        if label.subcategory_id:
            path += " / " + self.tree[label.subcategory_id].name
        self.outcomes.append(
            ClassificationItem(
                key,
                source,
                path,
                representative=representative,
                category_id=label.category_id,
                subcategory_id=label.subcategory_id,
            )
        )

    def unique(self) -> list[Item]:
        # Pick the longest actual span, never sum separate visits into a long one.
        return list({it.key: it for it in sorted(self.items, key=lambda x: x.seconds)}.values())


class ClassificationRepository:
    def __init__(self, db: Database):
        self.db = db

    def tree(self, conn: sqlite3.Connection) -> dict[str, Category]:
        bootstrap = conn.execute(
            "SELECT value FROM local_meta WHERE key='bootstrap_state'"
        ).fetchone()
        is_restoring = bootstrap is not None and str(bootstrap[0]) == "restoring"
        if (
            not is_restoring
            and not conn.execute("SELECT 1 FROM activity_categories LIMIT 1").fetchone()
        ):
            now = format_utc_us(self.db.clock.now_utc())
            for key, name, color in _DEFAULTS:
                parent = "cat-" + key
                for cid, pid, title in (
                    (parent, None, name),
                    ("subcat-" + key + "-other", parent, "其他"),
                ):
                    conn.execute(
                        """INSERT INTO activity_categories
                        (id,parent_id,name,color,created_at,updated_at,updated_by,received_from_peer,sync_seq)
                        VALUES (?,?,?,?,?,?,?,NULL,?)""",
                        (
                            cid,
                            pid,
                            title,
                            color,
                            now,
                            now,
                            self.db.instance_id,
                            self.db.next_sync_seq(),
                        ),
                    )
                    payload_hash = str(
                        sha256_text(
                            canonical_json_value({"color": color, "name": title, "parent_id": pid})
                        )
                    )
                    conn.execute(
                        """INSERT OR REPLACE INTO local_placeholder_seeds
                        (table_name, pk, initial_updated_at, initial_payload_hash, created_at)
                        VALUES ('activity_categories', ?, ?, ?, ?)""",
                        (cid, str(now), payload_hash, str(now)),
                    )
        return {
            r["id"]: Category(r["id"], r["name"], r["parent_id"], r["color"])
            for r in conn.execute("SELECT * FROM activity_categories WHERE deleted_at IS NULL")
        }

    def automatic_tree(self, conn: sqlite3.Connection) -> dict[str, Category]:
        tree = self.tree(conn)
        disabled = {
            r[0] for r in conn.execute("SELECT id FROM activity_categories WHERE enabled=0")
        }
        return {k: v for k, v in tree.items() if k not in disabled and v.parent_id not in disabled}

    def counts(self) -> tuple[int, int, int, int]:
        with self.db.read() as conn:
            counts = dict(conn.execute("SELECT state,count(*) FROM activity_queue GROUP BY state"))
            done = conn.execute(
                "SELECT count(*) FROM activity_labels WHERE deleted_at IS NULL"
            ).fetchone()[0]
            return (
                counts.get("pending", 0) + counts.get("waiting", 0),
                counts.get("failed", 0),
                done,
                conn.execute(
                    "SELECT count(*) FROM activity_queue WHERE state='pending' AND attempts>0"
                ).fetchone()[0],
            )

    def requeue(self, *, include_filtered: bool = False) -> None:
        with self.db.transaction() as conn:
            conn.execute(
                """UPDATE activity_queue SET state='pending', attempts=0, due=''
                            WHERE state!='filtered' OR ?""",
                (include_filtered,),
            )

    def _assign(self, conn: sqlite3.Connection, key: str, label: Label, source: str) -> None:
        old = conn.execute("SELECT updated_at FROM activity_labels WHERE id=?", (key,)).fetchone()
        now = hlc_next(self.db.clock.now_utc(), old[0] if old else None)
        conn.execute(
            """INSERT INTO activity_labels
            (id,category_id,subcategory_id,source,created_at,updated_at,updated_by,received_from_peer,sync_seq)
            VALUES (?,?,?,?,?,?,?,NULL,?) ON CONFLICT(id) DO UPDATE SET
            category_id=excluded.category_id, subcategory_id=excluded.subcategory_id,
            source=excluded.source, updated_at=excluded.updated_at, updated_by=excluded.updated_by,
            deleted_at=NULL, received_from_peer=NULL, sync_seq=excluded.sync_seq
            WHERE activity_labels.source!='manual' OR activity_labels.deleted_at IS NOT NULL OR excluded.source='manual'""",
            (
                key,
                label.category_id,
                label.subcategory_id,
                source,
                now,
                now,
                self.db.instance_id,
                self.db.next_sync_seq(),
            ),
        )
        conn.execute("DELETE FROM activity_queue WHERE id=?", (key,))

    def correct(self, key: str, label: Label) -> None:
        self.correct_many([key], label)

    def correct_many(
        self,
        keys: list[str],
        label: Label,
        *,
        multi: set[str] | None = None,
        remember: bool = True,
        spread: tuple[str | None, str | None] | None = None,
    ) -> None:
        with self.db.transaction() as conn:
            if not label.valid(self.tree(conn)):
                raise ValidationError("分类不存在或层级不匹配")
            spread_keys: dict[tuple[str, str], None] = {}
            for key in dict.fromkeys(keys):
                row = conn.execute(
                    "SELECT app,title FROM window_activity WHERE id=? AND deleted_at IS NULL",
                    (key,),
                ).fetchone()
                if not row:
                    raise ValidationError("活动记录不存在")
                self._assign(conn, key, label, "manual")
                if multi is None:
                    continue
                item = clean(key, 0, row[0], row[1], 0, 0, multi)
                if not item:
                    if remember:
                        raise ValidationError("无法为该活动建立映射")
                    continue
                if spread is not None:
                    spread_keys[item.key] = None
                if remember:
                    conn.execute(
                        "INSERT OR REPLACE INTO activity_mappings(app,title,category_id,subcategory_id) VALUES (?,?,?,?)",
                        (*item.key, label.category_id, label.subcategory_id),
                    )
            if spread is not None:
                start, end = spread
                for app, title in spread_keys:
                    self.spread_label(conn, app, title, label, start, end)

    def spread_label(
        self,
        conn: sqlite3.Connection,
        app: str,
        title: str,
        label: Label,
        start: str | None = None,
        end: str | None = None,
    ) -> int:
        """Rewrite matching historical labels in a range; an empty title matches the app only."""
        if start is not None and end is not None and start >= end:
            raise ValidationError("同步结束时间必须晚于开始时间")
        multi = bool(title)
        sql = """SELECT w.id,w.app,w.title,l.category_id,l.subcategory_id,l.source
            FROM window_activity w
            LEFT JOIN activity_labels l ON l.id=w.id AND l.deleted_at IS NULL
            WHERE w.deleted_at IS NULL"""
        args: list[str] = []
        if start is not None:
            sql += " AND w.started_at>=?"
            args.append(start)
        if end is not None:
            sql += " AND w.started_at<?"
            args.append(end)
        changed = 0
        for row in conn.execute(sql, args).fetchall():
            if entry_key(row[1], row[2], multi) != (app, title):
                continue
            if (
                row[5] == "manual"
                and row[3] == label.category_id
                and row[4] == label.subcategory_id
            ):
                continue
            self._assign(conn, row[0], label, "manual")
            changed += 1
        return changed

    def take(self, config: ClassificationSettings) -> Batch:
        now = self.db.clock.now_utc()
        # The recorder checkpoints live spans every 30s. Allow for a 10s polling interval.
        cutoff = format_utc_us(now - timedelta(seconds=45))
        multi = {app_key(app) for app in config.multipurpose}
        with self.db.transaction() as conn:
            rows = conn.execute(
                """SELECT w.* FROM activity_queue q JOIN window_activity w USING(id)
                WHERE q.state='pending' AND q.due<=? AND w.ended_at<=?
                AND w.deleted_at IS NULL AND w.received_from_peer IS NULL
                ORDER BY q.due LIMIT ?""",
                (format_utc_us(now), cutoff, PAGE),
            ).fetchall()
            batch = Batch(self.automatic_tree(conn) if rows else {}, len(rows))
            for row in rows:
                key = row["id"]
                duration = parse_utc_us(row["ended_at"]) - parse_utc_us(row["started_at"])
                item = clean(
                    key,
                    row["sync_seq"],
                    row["app"],
                    row["title"],
                    duration // timedelta(seconds=1),
                    config.minimum_seconds,
                    multi,
                )
                if item is None:
                    conn.execute("UPDATE activity_queue SET state='filtered' WHERE id=?", (key,))
                    batch.outcomes.append(ClassificationItem(key, "filtered"))
                    continue
                hit = conn.execute(
                    "SELECT category_id,subcategory_id FROM activity_mappings WHERE app=? AND title=?",
                    item.key,
                ).fetchone()
                if hit and (label := Label(*hit)).valid(batch.tree):
                    self._assign(conn, key, label, "cache")
                    batch.assigned(key, label, "cache")
                elif not config.enabled:
                    batch.outcomes.append(ClassificationItem(key, "waiting"))
                    conn.execute("UPDATE activity_queue SET state='waiting' WHERE id=?", (key,))
                else:
                    batch.items.append(item)
            for app in {it.app for it in batch.items}:
                desc = conn.execute(
                    "SELECT description FROM activity_descriptions WHERE app=?", (app,)
                ).fetchone()
                if desc:
                    batch.descriptions[app] = desc[0]
            return batch

    def finish(self, batch: Batch, results: dict[str, Label], interval: int) -> int:
        representatives = {it.key: it.id for it in batch.unique()}
        problems = {
            key: call.error or call.issues.get(key)
            for call in batch.calls
            if call.stage in ("single", "short", "long")
            for key in call.activity_ids
        }
        upstream = {
            key: call.error
            for call in batch.calls
            if call.error and call.error != "DEFERRED"
            for key in call.activity_ids
        }
        failures = 0
        with self.db.transaction() as conn:
            tree = self.automatic_tree(conn)
            if tree != batch.tree:
                batch.outcomes.extend(
                    ClassificationItem(it.id, "skipped", error="TREE_CHANGED") for it in batch.items
                )
                return 0
            # Publish new mappings after the batch. Repeats in this batch share the
            # same model answer and must not be reported as cache hits.
            learned: dict[tuple[str, str], Label] = {}
            for item in batch.items:
                # A correction removes the work item. Checkpoint updates advance sync_seq.
                row = conn.execute(
                    """SELECT q.attempts FROM activity_queue q JOIN window_activity w USING(id)
                        WHERE q.id=? AND w.sync_seq=? AND q.state='pending' AND w.deleted_at IS NULL""",
                    (item.id, item.seq),
                ).fetchone()
                rep = representatives[item.key]
                if not row:
                    batch.outcomes.append(
                        ClassificationItem(item.id, "skipped", error="CHANGED", representative=rep)
                    )
                    continue
                if desc := batch.descriptions.get(item.app):
                    conn.execute(
                        "INSERT OR IGNORE INTO activity_descriptions(app,description) VALUES (?,?)",
                        (item.app, desc),
                    )
                # A manual mapping may have been saved while the model was running.
                override = conn.execute(
                    "SELECT category_id,subcategory_id FROM activity_mappings WHERE app=? AND title=?",
                    item.key,
                ).fetchone()
                if override and (current := Label(*override)).valid(tree):
                    self._assign(conn, item.id, current, "cache")
                    batch.assigned(item.id, current, "cache", rep)
                    continue
                label = results.get(rep)
                if label and label.valid(tree):
                    self._assign(conn, item.id, label, "model")
                    batch.assigned(item.id, label, "model", rep)
                    learned[item.key] = label
                else:
                    code = problems.get(rep) or "MISSING"
                    if code == "DEFERRED":
                        code = upstream.get(rep, "DEFERRED")
                        if code == "DEFERRED":
                            batch.outcomes.append(
                                ClassificationItem(
                                    item.id, "skipped", error=code, representative=rep
                                )
                            )
                            continue
                    failures += 1
                    attempts = row[0] + 1
                    due = self.db.clock.now_utc() + timedelta(
                        minutes=interval * 2 ** (attempts - 1)
                    )
                    batch.outcomes.append(
                        ClassificationItem(
                            item.id,
                            "abstained" if code == "ABSTAIN" else "failed",
                            error=code,
                            attempts=attempts,
                            retry_at=format_utc_us(due) if attempts < 3 else None,
                            representative=rep,
                        )
                    )
                    conn.execute(
                        "UPDATE activity_queue SET attempts=?,due=?,state=? WHERE id=?",
                        (
                            attempts,
                            format_utc_us(due),
                            "failed" if attempts >= 3 else "pending",
                            item.id,
                        ),
                    )
            conn.executemany(
                """INSERT OR REPLACE INTO activity_mappings
                (app,title,category_id,subcategory_id) VALUES (?,?,?,?)""",
                ((*key, label.category_id, label.subcategory_id) for key, label in learned.items()),
            )
        return failures


def is_automatic_classification_change(
    conn: sqlite3.Connection, row: SyncRow, since_seq: int
) -> bool:
    """Recognize background classification writes after a frozen backup."""
    if row.table == "activity_categories":
        # The first automatic classification can seed the default taxonomy.
        return _is_intact_category_placeholder(conn, row)
    if row.table != "activity_labels" or row.payload.get("source") not in ("model", "cache"):
        return False
    if not row.is_deleted:
        return True
    # A live window checkpoint invalidates the previous automatic label.
    return (
        conn.execute(
            """SELECT 1 FROM window_activity WHERE id=? AND deleted_at IS NULL
           AND sync_seq>? AND received_from_peer IS NULL""",
            (row.pk, since_seq),
        ).fetchone()
        is not None
    )


def _is_intact_category_placeholder(conn: sqlite3.Connection, local: SyncRow) -> bool:
    if local.is_deleted:
        return False
    marker = conn.execute(
        """SELECT initial_updated_at, initial_payload_hash
           FROM local_placeholder_seeds
           WHERE table_name='activity_categories' AND pk=?""",
        (local.pk,),
    ).fetchone()
    if marker is None:
        return False
    if str(local.updated_at) != str(marker["initial_updated_at"]):
        return False
    current_hash = str(sha256_text(canonical_json_value(dict(local.payload))))
    return current_hash == str(marker["initial_payload_hash"])


def _read_classification_row(
    table_name: Literal["activity_categories", "activity_labels"],
    r: sqlite3.Row,
) -> SyncRow:
    fields = (
        ("parent_id", "name", "color")
        if table_name == "activity_categories"
        else ("category_id", "subcategory_id", "source")
    )
    return SyncRow(
        table=table_name,
        pk=r["id"],
        payload={k: r[k] for k in fields},
        created_at=r["created_at"],
        updated_at=r["updated_at"],
        updated_by=r["updated_by"],
        deleted_at=r["deleted_at"],
        received_from_peer=r["received_from_peer"],
        sync_seq=r["sync_seq"],
    )


def _upsert_category_preserving_enabled(conn: sqlite3.Connection, row: SyncRow) -> None:
    conn.execute(
        """INSERT INTO activity_categories
        (id, parent_id, name, color, enabled, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq)
        VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            parent_id = excluded.parent_id,
            name = excluded.name,
            color = excluded.color,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq""",
        (
            row.pk,
            row.payload["parent_id"],
            row.payload["name"],
            row.payload["color"],
            row.created_at,
            row.updated_at,
            row.updated_by,
            row.deleted_at,
            row.received_from_peer,
            row.sync_seq,
        ),
    )


def _upsert_label(conn: sqlite3.Connection, row: SyncRow) -> None:
    conn.execute(
        """INSERT INTO activity_labels
        (id, category_id, subcategory_id, source, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            category_id = excluded.category_id,
            subcategory_id = excluded.subcategory_id,
            source = excluded.source,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            updated_by = excluded.updated_by,
            deleted_at = excluded.deleted_at,
            received_from_peer = excluded.received_from_peer,
            sync_seq = excluded.sync_seq""",
        (
            row.pk,
            row.payload["category_id"],
            row.payload["subcategory_id"],
            row.payload["source"],
            row.created_at,
            row.updated_at,
            row.updated_by,
            row.deleted_at,
            row.received_from_peer,
            row.sync_seq,
        ),
    )


class ClassificationSyncAdapter(BaseSqliteSyncTableAdapter):
    """Windows publishes labels and taxonomy. Mobile peers cannot edit these tables."""

    def __init__(self, table: Literal["activity_categories", "activity_labels"]):
        self._table_name: Literal["activity_categories", "activity_labels"] = table
        self._apply_order = 50 if table == "activity_categories" else 51

    @property
    def table_name(self) -> str:
        return self._table_name

    @property
    def apply_order(self) -> int:
        return self._apply_order

    def extract_changes(
        self, conn: sqlite3.Connection, since_seq: int, target_peer_id: InstanceId
    ) -> tuple[SyncRow, ...]:
        return tuple(
            self.iter_changes(
                conn, since_seq=since_seq, upper_seq=2**63 - 1, target_peer_id=target_peer_id
            )
        )

    def iter_changes(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
    ) -> Iterator[SyncRow]:
        checked_since = require_sqlite_non_neg_int(since_seq, "since_seq")
        checked_upper = require_sqlite_non_neg_int(upper_seq, "upper_seq")
        checked_peer = require_identifier(target_peer_id, "target_peer_id")
        if self._table_name == "activity_categories":
            sql = (
                "SELECT * FROM activity_categories "
                "WHERE sync_seq>? AND sync_seq<=? "
                "AND (received_from_peer IS NULL OR received_from_peer!=?) "
                "ORDER BY sync_seq"
            )
        else:
            sql = (
                "SELECT * FROM activity_labels "
                "WHERE sync_seq>? AND sync_seq<=? "
                "AND (received_from_peer IS NULL OR received_from_peer!=?) "
                "ORDER BY sync_seq"
            )
        cursor = conn.execute(sql, (checked_since, checked_upper, checked_peer))
        try:
            for r in cursor:
                yield _read_classification_row(self._table_name, r)
        finally:
            cursor.close()

    def iter_snapshot_rows(self, conn: sqlite3.Connection) -> Iterator[SyncRow]:
        if self._table_name == "activity_categories":
            sql = "SELECT * FROM activity_categories ORDER BY id ASC"
        else:
            sql = "SELECT * FROM activity_labels ORDER BY id ASC"
        cursor = conn.execute(sql)
        try:
            for r in cursor:
                yield _read_classification_row(self._table_name, r)
        finally:
            cursor.close()

    @override
    def iter_changes_for_publish(
        self,
        conn: sqlite3.Connection,
        *,
        since_seq: int,
        upper_seq: int,
        target_peer_id: InstanceId,
        publish_role: SyncRole,
    ) -> Iterator[SyncPublishItem]:
        if publish_role == "mobile_client":
            return
        for row in self.iter_changes(
            conn,
            since_seq=since_seq,
            upper_seq=upper_seq,
            target_peer_id=target_peer_id,
        ):
            yield SyncPublishItem(row=row)

    def validate_row(self, row: SyncRow) -> None:
        p = row.payload
        if self._table_name == "activity_categories":
            if row.table != "activity_categories" or set(p) != {"parent_id", "name", "color"}:
                raise ValidationError("Invalid activity_categories schema", code="INVALID_SYNC_ROW")
            parent_id, name, color = p["parent_id"], p["name"], p["color"]
            if (
                (parent_id is not None and (not isinstance(parent_id, str) or not parent_id))
                or not isinstance(name, str)
                or not name.strip()
                or not isinstance(color, str)
                or not color
            ):
                raise ValidationError(
                    "Invalid activity_categories payload", code="INVALID_SYNC_ROW"
                )
            return
        if row.table != "activity_labels" or set(p) != {"category_id", "subcategory_id", "source"}:
            raise ValidationError("Invalid activity_labels schema", code="INVALID_SYNC_ROW")
        category_id, subcategory_id, source = p["category_id"], p["subcategory_id"], p["source"]
        if (
            not isinstance(category_id, str)
            or not category_id
            or (
                subcategory_id is not None
                and (not isinstance(subcategory_id, str) or not subcategory_id)
            )
            or source not in ("model", "cache", "manual")
        ):
            raise ValidationError("Invalid activity_labels payload", code="INVALID_SYNC_ROW")

    def apply_row(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        peer_instance_id: InstanceId,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        return self.apply_row_with_context(
            conn,
            row,
            context=SyncApplyContext.for_lan_push(
                peer_instance_id=peer_instance_id,
                trusted_role="mobile_client",
            ),
            next_sync_seq=next_sync_seq,
        )

    @override
    def apply_row_with_context(
        self,
        conn: sqlite3.Connection,
        row: SyncRow,
        *,
        context: SyncApplyContext,
        next_sync_seq: Callable[[], int],
    ) -> TableApplyOutcome:
        if context.trusted_role != "windows_primary":
            raise ValidationError("活动分类仅允许在 Windows 修改", code="WINDOWS_ONLY_TABLE")
        self.validate_row(row)
        if self._table_name == "activity_categories":
            raw_local = conn.execute(
                "SELECT * FROM activity_categories WHERE id=?", (row.pk,)
            ).fetchone()
            local = (
                _read_classification_row("activity_categories", raw_local) if raw_local else None
            )
            if (
                context.restore_mode
                and local is not None
                and _is_intact_category_placeholder(conn, local)
            ):
                replaced = replace(
                    row,
                    received_from_peer=context.channel_peer_id,
                    sync_seq=next_sync_seq(),
                )
                _upsert_category_preserving_enabled(conn, replaced)
                conn.execute(
                    "DELETE FROM local_placeholder_seeds WHERE table_name='activity_categories' AND pk=?",
                    (row.pk,),
                )
                conn.execute(
                    "DELETE FROM sync_publish_outbox WHERE table_name='activity_categories' AND pk=? AND sync_seq<=?",
                    (row.pk, local.sync_seq),
                )
                return TableApplyOutcome(
                    mutated=1,
                    generated_local_merges=0,
                    changed_keys_by_table={"activity_categories": frozenset({row.pk})},
                )
            merged, changed = merge_lww_row(local, row, context.channel_peer_id)
            if not changed:
                return TableApplyOutcome(mutated=0, generated_local_merges=0)
            _upsert_category_preserving_enabled(conn, replace(merged, sync_seq=next_sync_seq()))
            conn.execute(
                "DELETE FROM local_placeholder_seeds WHERE table_name='activity_categories' AND pk=?",
                (row.pk,),
            )
            return TableApplyOutcome(
                mutated=1,
                generated_local_merges=int(merged.received_from_peer is None),
                changed_keys_by_table={"activity_categories": frozenset({row.pk})},
            )

        raw_local = conn.execute("SELECT * FROM activity_labels WHERE id=?", (row.pk,)).fetchone()
        local = _read_classification_row("activity_labels", raw_local) if raw_local else None
        merged, changed = merge_lww_row(local, row, context.channel_peer_id)
        if not changed:
            return TableApplyOutcome(mutated=0, generated_local_merges=0)
        _upsert_label(conn, replace(merged, sync_seq=next_sync_seq()))
        return TableApplyOutcome(
            mutated=1,
            generated_local_merges=int(merged.received_from_peer is None),
            changed_keys_by_table={"activity_labels": frozenset({row.pk})},
        )
