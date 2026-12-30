from __future__ import annotations

from collections.abc import Callable, Sequence
from typing import Protocol

from lifeprism.contexts.custom_records.domain.model import (
    ENTRIES,
    TYPES,
    Entry,
    RecordType,
    Table,
    check,
    decode,
)
from lifeprism.shared import (
    MAX_CUSTOM_RECORD_WIRE_BYTES,
    ClockPort,
    ExpectedVersion,
    InstanceId,
    NotFoundError,
    SyncRow,
    UnitOfWork,
    ValidationError,
    VersionSnapshot,
    hlc_next,
    verify_expected_version,
)


class Repository(Protocol):
    def types(self, *, deleted_only: bool = False) -> list[SyncRow]: ...
    def entries(
        self,
        limit: int,
        offset: int,
        *,
        start_time: str | None = None,
        end_time: str | None = None,
    ) -> list[SyncRow]: ...
    def has_entries(self, key: str) -> bool: ...
    def is_restoring(self) -> bool: ...
    def get(self, table: Table, key: str) -> SyncRow | None: ...
    def save(self, row: SyncRow, *, mark_placeholder: bool = False) -> SyncRow: ...


class Attachment(Protocol):
    @property
    def id(self) -> str: ...
    @property
    def media_kind(self) -> str: ...


class Media(Protocol):
    def list_for_owner(self, owner_type: str, owner_id: str) -> Sequence[Attachment]: ...
    def consume_record_draft(
        self, owner_id: str, attachment_id: str, *, publish: bool
    ) -> Attachment: ...
    def delete_for_owner(self, owner_type: str, owner_id: str) -> int: ...
    def delete_attachment(self, attachment_id: str) -> bool: ...
    def update_sort_order(self, attachment_id: str, sort_order: int) -> object: ...
    def update_transcript(self, attachment_id: str, transcript_text: str | None) -> object: ...


class RecordsService:
    def __init__(
        self,
        repo: Repository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance: InstanceId,
        media: Media,
        *,
        on_type_saved: Callable[[str], None] | None = None,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._instance = instance
        self._media = media
        self._on_type_saved = on_type_saved

    def lookup(self, table: Table, key: str) -> SyncRow | None:
        row = self._repo.get(table, key)
        return row if row and not row.is_deleted else None

    def deleted_types(self) -> list[SyncRow]:
        """Historical display schemas only. Never initialize the default type on this path."""
        return self._repo.types(deleted_only=True)

    def types(self, *, seed_defaults: bool = True) -> list[SyncRow]:
        if not seed_defaults:
            return self._repo.types()
        with self._uow.transaction():
            # A tombstone counts as seeded: deleting the starter type is permanent.
            # Never create local starter placeholders while restoring a backup.
            if not self._repo.is_restoring() and self._repo.get(TYPES, "quick-note") is None:
                self._write(
                    TYPES,
                    "quick-note",
                    RecordType("随手记", "", "NotebookPen", "#437765", "manual", False, 0, ()),
                    None,
                    mark_placeholder=True,
                )
            return self._repo.types()

    def entries(
        self,
        limit: int,
        offset: int,
        *,
        start_time: str | None = None,
        end_time: str | None = None,
    ) -> list[SyncRow]:
        return self._repo.entries(limit, offset, start_time=start_time, end_time=end_time)

    def _baseline(self, table: Table, key: str, expected: ExpectedVersion) -> SyncRow | None:
        old = self._repo.get(table, key)
        actual = VersionSnapshot(
            resource_type=table,
            resource_id=key,
            instance_id=self._instance,
            state="absent" if not old else "deleted" if old.is_deleted else "active",
            sync_seq=old.sync_seq if old else 0,
            deleted_at=old.deleted_at if old else None,
            latest=old if (old is not None and not old.is_deleted) else None,
        )
        verify_expected_version(expected=expected, actual=actual)
        if old:
            check(not old.is_deleted and old.payload["source_kind"] == "manual", "该项目只读")
        return old

    def _write(
        self,
        table: Table,
        key: str,
        item: RecordType | Entry,
        old: SyncRow | None,
        *,
        delete: bool = False,
        mark_placeholder: bool = False,
    ) -> SyncRow:
        now = hlc_next(self._clock.now_utc(), old.updated_at if old else None)
        row = SyncRow(
            table=table,
            pk=key,
            payload=item.payload(),
            created_at=old.created_at if old else now,
            updated_at=now,
            updated_by=self._instance,
            deleted_at=now if delete else None,
        )
        # The write budget reserves space for a future tombstone. Legacy rows can
        # still be deleted locally, even if their payload cannot fit a sync page.
        if table == ENTRIES and not delete:
            size = row.estimated_wire_bytes()
            if size > MAX_CUSTOM_RECORD_WIRE_BYTES:
                raise ValidationError(
                    f"记录内容过大 (ID {key})。编码后约 {size} 字节。"
                    f"保存上限为 {MAX_CUSTOM_RECORD_WIRE_BYTES} 字节。"
                    "请缩小字段或正文后重新保存。删除会保留原内容, 无法保证恢复同步。",
                    code="RECORD_SYNC_PAYLOAD_TOO_LARGE",
                )
        return self._repo.save(row, mark_placeholder=mark_placeholder)

    def save_type(self, key: str, item: RecordType, expected: ExpectedVersion) -> SyncRow:
        with self._uow.transaction():
            old = self._baseline(TYPES, key, expected)
            check(item.source_kind == "manual", "外部导入只读")
            if old:
                previous = decode(old)
                if isinstance(previous, RecordType):
                    item.validate_change(previous)
            # Independent offline creations can already share a name. Only check a new name.
            if old is None or old.payload["name"] != item.name:
                check(
                    not any(
                        row.payload["name"] == item.name and row.payload["source_kind"] == "manual"
                        for row in self._repo.types()
                    ),
                    "已有同名类型",
                )
            saved = self._write(TYPES, key, item, old)
        if self._on_type_saved is not None:
            self._on_type_saved(key)
        return saved

    def save_entry(
        self,
        key: str,
        item: Entry,
        expected: ExpectedVersion,
        remove: list[str],
        transcripts: dict[str, str],
        media_order: list[str] | None,
    ) -> SyncRow:
        with self._uow.transaction():
            old = self._baseline(ENTRIES, key, expected)
            previous = decode(old) if old else None
            check(
                item.source_kind == "manual"
                and (not old or old.payload["type_id"] == item.type_id),
                "不能更换记录类型",
            )
            row = self._repo.get(TYPES, item.type_id)
            if not row or row.is_deleted:
                raise NotFoundError("找不到记录类型")
            schema = decode(row)
            if not isinstance(schema, RecordType):
                raise NotFoundError("记录类型无效")
            check(not schema.archived or old is not None, "类型已归档")
            item.validate_fields(schema, previous if isinstance(previous, Entry) else None)
            attachments = {
                a.id: a.media_kind for a in self._media.list_for_owner("custom_record", key)
            }
            check(len(set(remove)) == len(remove), "移除的附件不能重复")
            for attachment_id in remove:
                if attachment_id in attachments:
                    self._media.delete_attachment(attachment_id)
                    del attachments[attachment_id]
                else:
                    self._media.consume_record_draft(key, attachment_id, publish=False)
            if media_order is not None:
                ordered_ids = set(media_order)
                check(
                    len(media_order) == len(ordered_ids) and ordered_ids >= attachments.keys(),
                    "附件已发生变化。请重新打开记录",
                )
                for index, attachment_id in enumerate(media_order):
                    if attachment_id not in attachments:
                        added = self._media.consume_record_draft(key, attachment_id, publish=True)
                        attachments[attachment_id] = added.media_kind
                    self._media.update_sort_order(attachment_id, index)
            for attachment_id, text in transcripts.items():
                check(attachments.get(attachment_id) == "audio", "录音不存在")
                self._media.update_transcript(attachment_id, text)
            check(
                bool(item.content_md.strip() or item.fields or attachments),
                "请填写正文、字段或添加媒体",
            )
            return self._write(ENTRIES, key, item, old)

    def delete(self, table: Table, key: str, expected: ExpectedVersion) -> None:
        with self._uow.transaction():
            row = self._baseline(table, key, expected)
            if not row:
                raise NotFoundError("未找到记录")
            if table == TYPES:
                check(not self._repo.has_entries(key), "类型下仍有记录。请改用归档")
            else:
                self._media.delete_for_owner("custom_record", key)
            self._write(table, key, decode(row), row, delete=True)
