from __future__ import annotations

from lifeprism.contexts.activity.application.review import (
    ActivityCategory,
    ActivityEntry,
    ActivityMapping,
)
from lifeprism.contexts.activity.domain.classification import Label, app_key
from lifeprism.contexts.activity.infra.classification import ClassificationRepository
from lifeprism.shared import ValidationError, hlc_next, new_uuid7


class ActivityReview:
    def __init__(self, repo: ClassificationRepository):
        self.repo = repo
        self.db = repo.db

    def categories(self, *, seed_defaults: bool = True) -> list[ActivityCategory]:
        with self.db.transaction() if seed_defaults else self.db.read() as conn:
            if seed_defaults:
                self.repo.tree(conn)
            return [
                ActivityCategory(r[0], r[1], r[2], r[3], bool(r[4]))
                for r in conn.execute(
                    "SELECT id,parent_id,name,color,enabled FROM activity_categories WHERE deleted_at IS NULL ORDER BY created_at ASC, id ASC"
                )
            ]

    def save_category(
        self, key: str | None, parent: str | None, name: str, color: str, enabled: bool
    ) -> str:
        with self.db.transaction() as conn:
            tree = self.repo.tree(conn)
            if parent is not None and (parent not in tree or tree[parent].parent_id is not None):
                raise ValidationError("主分类不存在")
            if not name.strip() or any(
                v.parent_id == parent
                and v.name.casefold() == name.strip().casefold()
                and v.id != key
                for v in tree.values()
            ):
                raise ValidationError("分类名称不能为空或重复")
            if key is not None and (key not in tree or tree[key].parent_id != parent):
                raise ValidationError("分类不存在或层级不匹配")
            old = conn.execute(
                "SELECT updated_at FROM activity_categories WHERE id=?", (key,)
            ).fetchone()
            stamp = hlc_next(self.db.clock.now_utc(), old[0] if old else None)
            key = key or new_uuid7()
            conn.execute(
                """INSERT INTO activity_categories(id,parent_id,name,color,enabled,created_at,updated_at,updated_by,received_from_peer,sync_seq)
                VALUES(?,?,?,?,?,?,?,?,NULL,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,
                color=excluded.color,enabled=excluded.enabled,updated_at=excluded.updated_at,
                updated_by=excluded.updated_by,received_from_peer=NULL,sync_seq=excluded.sync_seq""",
                (
                    key,
                    parent,
                    name.strip(),
                    color,
                    enabled,
                    stamp,
                    stamp,
                    self.db.instance_id,
                    self.db.next_sync_seq(),
                ),
            )
            conn.execute(
                "DELETE FROM local_placeholder_seeds WHERE table_name='activity_categories' AND pk=?",
                (key,),
            )
            return key

    def remove_category(self, key: str, target: Label | None) -> None:
        with self.db.transaction() as conn:
            tree = self.repo.tree(conn)
            if key not in tree:
                raise ValidationError("分类不存在")
            removed = {k for k, v in tree.items() if k == key or v.parent_id == key}
            if target and (
                not target.valid(tree)
                or target.category_id in removed
                or target.subcategory_id in removed
            ):
                raise ValidationError("请指定有效的替代分类")
            refs = conn.execute(
                """SELECT id,updated_at FROM activity_labels WHERE deleted_at IS NULL
                AND (category_id=? OR subcategory_id=?)""",
                (key, key),
            ).fetchall()
            mapped = conn.execute(
                "SELECT 1 FROM activity_mappings WHERE category_id=? OR subcategory_id=?",
                (key, key),
            ).fetchone()
            if not target and (refs or mapped):
                raise ValidationError("该分类已有活动或映射。请先选择替代分类")
            if target:
                for row in refs:
                    conn.execute(
                        """UPDATE activity_labels SET category_id=?,subcategory_id=?,updated_at=?,updated_by=?,received_from_peer=NULL,sync_seq=? WHERE id=?""",
                        (
                            target.category_id,
                            target.subcategory_id,
                            hlc_next(self.db.clock.now_utc(), row[1]),
                            self.db.instance_id,
                            self.db.next_sync_seq(),
                            row[0],
                        ),
                    )
                conn.execute(
                    "UPDATE activity_mappings SET category_id=?,subcategory_id=? WHERE category_id=? OR subcategory_id=?",
                    (target.category_id, target.subcategory_id, key, key),
                )
            for cid in removed:
                old = conn.execute(
                    "SELECT updated_at FROM activity_categories WHERE id=?", (cid,)
                ).fetchone()
                now = hlc_next(self.db.clock.now_utc(), old[0])
                conn.execute(
                    "UPDATE activity_categories SET updated_at=?,deleted_at=?,updated_by=?,received_from_peer=NULL,sync_seq=? WHERE id=?",
                    (now, now, self.db.instance_id, self.db.next_sync_seq(), cid),
                )
                conn.execute(
                    "DELETE FROM local_placeholder_seeds WHERE table_name='activity_categories' AND pk=?",
                    (cid,),
                )

    def logs(
        self,
        start: str,
        end: str,
        search: str,
        category: str | None,
        sub: str | None,
        order: str,
        limit: int,
        offset: int,
        activity_id: str | None = None,
    ) -> tuple[list[ActivityEntry], int]:
        if end <= start:
            raise ValidationError("结束时间必须晚于开始时间")
        sql = """ FROM window_activity w LEFT JOIN activity_labels l ON l.id=w.id AND l.deleted_at IS NULL
            WHERE w.deleted_at IS NULL AND w.started_at<? AND w.ended_at>?"""
        args: list[str] = [end, start]
        if activity_id:
            sql += " AND w.id=?"
            args.append(activity_id)
        if search:
            sql += " AND (instr(lower(w.app),lower(?)) OR instr(lower(w.title),lower(?)))"
            args.extend((search, search))
        if category == "":
            sql += " AND l.category_id IS NULL"
        elif category:
            sql += " AND l.category_id=?"
            args.append(category)
        if sub:
            sql += " AND l.subcategory_id=?"
            args.append(sub)
        sort = {
            "recent": "w.started_at DESC",
            "oldest": "w.started_at",
            "longest": "(julianday(w.ended_at)-julianday(w.started_at)) DESC",
            "shortest": "(julianday(w.ended_at)-julianday(w.started_at))",
        }[order]
        with self.db.read() as conn:
            total = conn.execute("SELECT count(*)" + sql, args).fetchone()[0]
            rows = conn.execute(
                "SELECT w.id,w.app,w.title,w.started_at,w.ended_at,l.category_id,l.subcategory_id"
                + sql
                + " ORDER BY "
                + sort
                + ",w.id LIMIT ? OFFSET ?",
                (*args, limit, offset),
            ).fetchall()
            descriptions = dict(conn.execute("SELECT app,description FROM activity_descriptions"))
            return [
                ActivityEntry(
                    r[0], r[1], r[2], r[3], r[4], r[5], r[6], descriptions.get(app_key(r["app"]))
                )
                for r in rows
            ], total

    def mappings(
        self, search: str, kind: str, limit: int, offset: int
    ) -> tuple[list[ActivityMapping], int]:
        sql = """ FROM activity_mappings m LEFT JOIN activity_descriptions d USING(app)
            WHERE (instr(lower(m.app),lower(?)) OR instr(lower(m.title),lower(?)))"""
        if kind == "multi":
            sql += " AND m.title!=''"
        elif kind == "single":
            sql += " AND m.title=''"
        with self.db.read() as conn:
            total = conn.execute("SELECT count(*)" + sql, (search, search)).fetchone()[0]
            rows = conn.execute(
                "SELECT m.app,m.title,m.category_id,m.subcategory_id,d.description"
                + sql
                + " ORDER BY m.app,m.title LIMIT ? OFFSET ?",
                (search, search, limit, offset),
            )
            return [ActivityMapping(*r) for r in rows], total

    def edit_mappings(
        self,
        keys: list[tuple[str, str]],
        target: Label | None,
        *,
        spread: tuple[str | None, str | None] | None = None,
    ) -> None:
        with self.db.transaction() as conn:
            if target and not target.valid(self.repo.tree(conn)):
                raise ValidationError("分类不存在或层级不匹配")
            updated: list[tuple[str, str]] = []
            for app, title in set(keys):
                if target:
                    result = conn.execute(
                        "UPDATE activity_mappings SET category_id=?,subcategory_id=? WHERE app=? AND title=?",
                        (target.category_id, target.subcategory_id, app, title),
                    )
                else:
                    result = conn.execute(
                        "DELETE FROM activity_mappings WHERE app=? AND title=?", (app, title)
                    )
                if not result.rowcount:
                    raise ValidationError("映射已变更。请刷新后重试")
                if target:
                    updated.append((app, title))
            if target and spread is not None:
                start, end = spread
                for app, title in updated:
                    self.repo.spread_label(conn, app, title, target, start, end)
