"""Personal mailbox coordinator shared by loopback IPC and the pinned LAN host."""

from __future__ import annotations

import base64
import hashlib
import threading
import time
from contextlib import closing
from dataclasses import dataclass, field
from typing import TYPE_CHECKING, Literal

from pydantic import BaseModel, ConfigDict, Field

from lifeprism.contexts.sync.domain.s3_models import DEVICE_ROSTER_REL_KEY, RosterDeviceEntry
from lifeprism.contexts.transfer.application.mailbox import (
    LIFETIME,
    MAX_BYTES,
    Envelope,
    Kind,
    Mailbox,
    TransferError,
)
from lifeprism.contexts.transfer.infra.sqlite_mailbox import SqliteMailbox

if TYPE_CHECKING:
    from lifeprism.bootstrap import AppContainer
    from lifeprism.s3_service import S3Service

CHUNK = 384 * 1024
LAN_WAIT_SECONDS = 5.0


class LocalTransferSync(BaseModel):
    """Only the local desktop API can request an immediate mailbox exchange."""

    model_config = ConfigDict(extra="forbid", strict=True)
    op: Literal["sync"]
    thread: str = Field(pattern="^[a-f0-9]{64}$")


class TransferCommand(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    op: Literal["enable", "disable", "list", "push", "read", "retry", "pending", "ack"]
    id: str = Field(default="", pattern="^[a-f0-9]{32}$")
    kind: Kind = "text"
    name: str = Field(default="", max_length=255)
    created: int = Field(default=0, ge=0)
    total: int = Field(default=0, ge=0, le=MAX_BYTES)
    offset: int = Field(default=0, ge=0, le=MAX_BYTES)
    data: str = Field(default="", max_length=CHUNK * 4 // 3, repr=False)
    digest: str = Field(default="", pattern="^[0-9a-f]{64}$")
    thread: str = Field(default="", max_length=64)


def _id(instance: str) -> str:
    return hashlib.sha256(instance.encode()).hexdigest()[:32]


def _digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _slots(app: AppContainer) -> tuple[RosterDeviceEntry, RosterDeviceEntry, str] | None:
    state = app.s3_state_store.get_state()
    if (
        not state
        or not state.vault_id
        or state.init_state != "READY"
        or not state.local_slot_id
        or state.remote_halt_reason
        or state.read_only_restore_only
        or state.handover_freeze_state != "none"
    ):
        return None
    cp = app.s3_state_store.get_roster_checkpoint(state.vault_id)
    if not cp or not cp[1]:
        return None
    roster = cp[0].verified_roster
    local = roster.device_by_slot(state.local_slot_id)
    peers = [p for p in roster.devices if p.status == "active" and p.role == "mobile_client"]
    if (
        not local
        or local.status != "active"
        or local.instance_id != app.instance_id
        or roster.active_primary_slot_id != local.slot_id
        or len(peers) != 1
    ):
        return None
    return local, peers[0], cp[1]


def current_peer(app: AppContainer) -> str:
    paired = app.pairing_service.list_peers()
    if len(paired) == 1:
        return str(paired[0].peer_instance_id)
    slots = _slots(app)
    if slots and (not paired or any(p.peer_instance_id == slots[1].instance_id for p in paired)):
        return str(slots[1].instance_id)
    raise TransferError("请先配对一台手机或确认云端只关联一台手机。")


@dataclass
class _Partial:
    identity: tuple[str, Kind, str, int, int, str]
    updated: float
    payload: bytearray = field(default_factory=bytearray, repr=False)


class PersonalTransfers:
    """No handles, files or workers are created until the local preference is enabled."""

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._contact = threading.Condition(self._lock)
        self._relay_lock = threading.Lock()
        self._stop = threading.Event()
        self._stop.set()
        self._partials: dict[tuple[str, bool, str], _Partial] = {}
        self._seen: tuple[str, float] = ("", 0)
        self._notice = ""

    def enable(self, app: AppContainer, s3: S3Service) -> None:
        with self._lock:
            if not self._stop.is_set():
                return
            self._stop = threading.Event()
            threading.Thread(
                target=self._maintain,
                args=(app, s3, self._stop),
                name="personal-transfer",
                daemon=True,
            ).start()

    def stop(self) -> None:
        with self._lock:
            self._stop.set()
            self._contact.notify_all()
            self._partials.clear()
            self._notice = ""
            self._seen = ("", 0)

    @staticmethod
    def open_mailbox(app: AppContainer, peer: str) -> SqliteMailbox:
        return SqliteMailbox.for_app(app.settings, _id(str(app.instance_id)), _id(peer))

    def _maintain(self, app: AppContainer, s3: S3Service, stop: threading.Event) -> None:
        verified: dict[str, tuple[str, str]] = {}
        last_check = 0.0
        while not stop.is_set():
            try:
                with self._lock:
                    if stop.is_set():
                        return
                    self._discard_stale_parts(time.monotonic())
                try:
                    peer = current_peer(app)
                except TransferError:
                    stop.wait(12)
                    continue
                store = self.open_mailbox(app, peer)
                try:
                    now = int(time.time())
                    store.expire(now)
                    # While direct exchange is healthy, poll the relay only for
                    # earlier offline deliveries and cleanup, or stalled sends.
                    if (
                        not self._recent(peer)
                        or time.monotonic() - last_check >= 120
                        or store.ids(now, "pending")
                    ):
                        with self._relay_lock:
                            self.relay_once(app, s3, peer, store, now, stop, verified)
                        last_check = time.monotonic()
                    if not stop.is_set():
                        self._notice = ""
                finally:
                    store.close()
            except TransferError:
                if not stop.is_set():
                    self._notice = "暂时无法中转\uff0c请检查对象存储连接和设备授权。"
            except Exception:
                if not stop.is_set():
                    self._notice = "传输暂时不可用\uff0c请检查连接或重新同步设备。"
            stop.wait(12)

    def _discard_stale_parts(self, stamp: float) -> None:
        self._partials = {k: v for k, v in self._partials.items() if stamp - v.updated < 120}

    def _recent(self, peer: str) -> bool:
        seen_peer, when = self._seen
        return seen_peer == peer and time.monotonic() - when < 10

    def sync_now(self, app: AppContainer, s3: S3Service, thread: str) -> dict[str, object]:
        """Local command only. Neither the relay nor waiting for a phone may block LAN calls."""
        with self._lock:
            stop = self._stop
            if stop.is_set():
                raise TransferError("请先在电脑设置中启用文件传输。")
            peer = current_peer(app)
            if thread != _id(str(app.instance_id)) + _id(peer):
                raise TransferError("设备已切换。请重新打开传输助手。")
        started = time.monotonic()
        if not self._relay_lock.acquire(timeout=10):
            raise TransferError("仍在同步。请稍后查看。")
        try:
            if stop.is_set() or current_peer(app) != peer:
                raise TransferError("传输会话已改变。")
            with closing(self.open_mailbox(app, peer)) as store:
                try:
                    cloud = self.relay_once(
                        app, s3, peer, store, int(time.time()), stop, manual=True
                    )
                except Exception:
                    raise TransferError("无法同步。请检查对象存储连接和设备授权。") from None
        finally:
            self._relay_lock.release()

        def contacted() -> bool:
            return self._seen[0] == peer and self._seen[1] >= started

        with self._contact:
            if not cloud:
                # The pinned connection is initiated by iOS. Wait for a *new* request,
                # never report success based on a cached heartbeat or a local list.
                self._contact.wait_for(
                    lambda: stop.is_set() or contacted(), timeout=LAN_WAIT_SECONDS
                )
            if stop.is_set() or current_peer(app) != peer:
                raise TransferError("传输会话已改变。")
            self._notice = ""
            return {"result": "cloud" if cloud else "lan" if contacted() else "waiting"}

    def relay_once(
        self,
        app: AppContainer,
        s3: S3Service,
        peer: str,
        store: SqliteMailbox,
        now: int,
        stop: threading.Event,
        verified: dict[str, tuple[str, str]] | None = None,
        *,
        manual: bool = False,
    ) -> bool:
        from lifeprism.adapters.sync.transfer_relay import S3TransferRelay

        slots = _slots(app)
        if not slots or slots[1].instance_id != peer or stop.is_set():
            return False
        local, other, etag = slots
        state = app.s3_state_store.get_state()
        if not state or not state.key_ref or not state.vault_id:
            return False
        keys = app.s3_key_store.load(state.key_ref)
        if (
            not keys
            or not keys.device_seed_32b
            or keys.local_slot_id != local.slot_id
            or keys.vault_id != state.vault_id
            or keys.device_pubkey_32b != base64.b64decode(local.device_pubkey_b64)
        ):
            raise TransferError("设备授权已改变")
        with s3.client() as client:
            head = client.head_object(DEVICE_ROSTER_REL_KEY)
            if not head or head.etag != etag or _slots(app) != slots:
                raise TransferError("请先更新设备授权")

            def active() -> bool:
                return not stop.is_set() and _slots(app) == slots and current_peer(app) == peer

            if not active():
                return False
            relay = S3TransferRelay(
                client,
                s3.crypto,
                state.vault_id,
                local.slot_id,
                other.slot_id,
                keys.device_seed_32b,
                base64.b64decode(other.device_pubkey_b64),
                keys.rdk_32b,
                local_id=store.local,
                peer_id=store.peer,
                active=active,
                verified_receipts=verified if verified is not None else {},
            )
            # Keep the LAN grace period while a phone is actively exchanging data.
            cutoff = now - 60 if self._recent(peer) else None if manual else now - 5
            Mailbox(store, relay=relay).sync(now, dispatch_before=cutoff)
            return True

    def execute(
        self, app: AppContainer, cmd: TransferCommand, *, remote: str | None = None
    ) -> dict[str, object]:
        with self._lock:
            if self._stop.is_set():
                raise TransferError("请先在电脑设置中启用文件传输。")
            lan = remote is not None
            if cmd.op not in (
                {"push", "pending", "read", "ack"} if lan else {"list", "push", "read", "retry"}
            ):
                raise TransferError("此操作不可用。")
            peer = current_peer(app)
            if lan and remote != peer:
                raise TransferError("设备与当前会话不符。")
            store = self.open_mailbox(app, peer)
            try:
                now = int(time.time())
                thread = store.local + store.peer
                if lan:
                    self._seen = (peer, time.monotonic())
                    self._contact.notify_all()
                elif cmd.op != "list" and cmd.thread != thread:
                    raise TransferError("设备已切换。请重新打开传输助手。")
                if cmd.op == "list":
                    return dict(thread=thread, items=store.summaries(now), notice=self._notice)
                if cmd.op == "pending":
                    return dict(ids=store.outgoing(now)[:64])
                if not cmd.id:
                    raise TransferError("消息编号无效。")
                if cmd.op == "push":
                    return self._push(store, cmd, now, lan)
                item, status = store.get(cmd.id, now)
                if lan and item.sender != store.local:
                    raise TransferError("消息不属于此设备。")
                if cmd.op == "read":
                    if cmd.offset >= len(item.payload):
                        raise TransferError("分片位置无效。")
                    return dict(
                        id=item.transfer_id,
                        kind=item.kind,
                        name=item.name,
                        created=item.created_at,
                        total=len(item.payload),
                        offset=cmd.offset,
                        digest=_digest(item.payload),
                        data=base64.b64encode(
                            item.payload[cmd.offset : cmd.offset + CHUNK]
                        ).decode(),
                    )
                if cmd.op == "ack" and cmd.digest == _digest(item.payload):
                    store.mark(cmd.id, "delivered")
                    return {"id": cmd.id}
                if (
                    cmd.op == "retry"
                    and item.sender == store.local
                    and status in ("pending", "failed")
                ):
                    store.mark(cmd.id, "pending")
                    return {"id": cmd.id}
                raise TransferError("消息状态已改变。")
            finally:
                store.close()

    def _push(
        self, store: SqliteMailbox, cmd: TransferCommand, now: int, lan: bool
    ) -> dict[str, object]:
        if not cmd.digest or not now - LIFETIME < cmd.created <= now + 300:
            raise TransferError("时间或校验信息无效。")
        try:
            chunk = base64.b64decode(cmd.data, validate=True)
        except ValueError:
            raise TransferError("分片格式无效。") from None
        if not chunk or cmd.offset + len(chunk) > cmd.total:
            raise TransferError("分片大小无效。")
        stamp = time.monotonic()
        self._discard_stale_parts(stamp)
        k = store.peer, lan, cmd.id
        identity = (cmd.id, cmd.kind, cmd.name, cmd.created, cmd.total, cmd.digest)
        if cmd.offset == 0:
            if len(self._partials) >= 4 and k not in self._partials:
                raise TransferError("正在传输其他文件。请稍后重试。")
            self._partials[k] = _Partial(identity, stamp)
        part = self._partials.get(k)
        if not part or part.identity != identity or len(part.payload) != cmd.offset:
            raise TransferError("分片顺序无效。请重试。")
        part.updated = stamp
        part.payload.extend(chunk)
        offset = len(part.payload)
        if offset == cmd.total:
            del self._partials[k]
            payload = bytes(part.payload)
            if _digest(payload) != cmd.digest:
                raise TransferError("文件校验失败。")
            sender, recipient = (store.peer, store.local) if lan else (store.local, store.peer)
            item = Envelope(cmd.id, sender, recipient, cmd.created, cmd.kind, cmd.name, payload)
            if lan:
                Mailbox(store).receive(item, now)
            else:
                store.add(item, "pending")
        return {"id": cmd.id, "offset": offset}
