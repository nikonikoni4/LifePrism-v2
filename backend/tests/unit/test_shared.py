from __future__ import annotations

import uuid
from datetime import UTC, datetime, timedelta, timezone
from typing import cast

import pytest
from hypothesis import given
from hypothesis import strategies as st

from lifeprism.shared import (
    SQLITE_INT64_MAX,
    ConflictError,
    DomainError,
    ExpectedVersion,
    InstanceId,
    InvalidTransitionError,
    NotFoundError,
    ResourceNotFoundError,
    StaleVersionError,
    UtcTimestamp,
    ValidationError,
    VersionSnapshot,
    canonical_vv,
    dot_seen,
    dumps_vv,
    epoch_ns_to_utc,
    format_utc_us,
    hlc_next,
    loads_vv,
    new_uuid7,
    normalize_lf,
    parse_local_date,
    parse_utc_us,
    require_ascii_device_prefix,
    require_identifier,
    require_sqlite_non_neg_int,
    require_valid_utf8,
    sha256_bytes,
    sha256_text,
    utc_abs_diff_exceeds,
    validate_sha256,
    verify_expected_version,
    vv_eq,
    vv_get,
    vv_inc,
    vv_leq,
    vv_merge,
    vv_strict_lt,
)
from lifeprism.shared import ids as ids_mod

_ACTORS = st.sampled_from(["win#a", "ios#b", "ipad#c"])
_VV_STRATEGY = st.dictionaries(_ACTORS, st.integers(min_value=0, max_value=50))


def test_uuid7_format_and_strict_monotonic_ordering() -> None:
    generated = [new_uuid7() for _ in range(200)]
    for raw in generated:
        parsed = uuid.UUID(raw)
        assert parsed.version == 7
        assert parsed.variant == uuid.RFC_4122
    assert generated == sorted(generated)
    assert len(set(generated)) == len(generated)


def test_uuid7_4096_burst_rollover_and_backward_clock_step(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Start far ahead of wall clock so global _last_ms advances cleanly into our controlled epoch.
    base_ms = 2_000_000_000_000
    current_ns = base_ms * 1_000_000
    monkeypatch.setattr(ids_mod.time, "time_ns", lambda: current_ns)

    # Burst > 4096 IDs within the exact same millisecond -> exercises rand_a rollover branch
    burst = [new_uuid7() for _ in range(4200)]
    assert burst == sorted(burst)
    assert len(set(burst)) == 4200
    first_ts_ms = uuid.UUID(burst[0]).int >> 80
    last_ts_ms = uuid.UUID(burst[-1]).int >> 80
    assert first_ts_ms == base_ms
    assert last_ts_ms > first_ts_ms

    # Simulate OS NTP backward clock jump -> monotonicity must still hold
    current_ns = (base_ms - 60_000) * 1_000_000
    after_rewind = new_uuid7()
    assert after_rewind > burst[-1]


def test_sha256_and_local_date_validation() -> None:
    digest = sha256_text("hello")
    assert digest == sha256_bytes(b"hello")
    assert validate_sha256(str(digest)) == digest

    for bad in ("", "abc", str(digest).upper(), "g" * 64):
        with pytest.raises(ValueError, match="Invalid SHA-256"):
            validate_sha256(bad)

    assert str(parse_local_date("2026-12-08")) == "2026-12-08"
    for bad_date in (
        "2026-13-01",
        "2026-2-8",
        "2026/12/08",
        "2026-12-08T00:00:00Z",
        "2026-W01-1",
    ):
        with pytest.raises(ValueError, match=r"YYYY-MM-DD|month must be|Invalid isoformat"):
            parse_local_date(bad_date)


def test_utc_formatting_and_strict_canonical_parsing() -> None:
    naive = datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC).replace(tzinfo=None)
    with pytest.raises(ValueError, match="Naive datetime"):
        format_utc_us(naive)
    with pytest.raises(ValueError, match="Naive datetime"):
        hlc_next(naive, None)

    plus8 = datetime(2026, 12, 8, 18, 0, 0, 123456, tzinfo=timezone(timedelta(hours=8)))
    formatted = format_utc_us(plus8)
    assert formatted == "2026-12-08T10:00:00.123456Z"
    assert parse_utc_us(formatted) == datetime(2026, 12, 8, 10, 0, 0, 123456, tzinfo=UTC)

    # Non-canonical widths MUST be rejected so SQLite lexicographic ordering never breaks
    for bad_ts in (
        "2026-1-2T3:4:5.1Z",
        "2026-12-08T10:00:00.1Z",
        "2026-12-08T9:00:00.000000Z",
        "2026-12-08T10:00:00Z",
        "2026-12-08T10:00:00.000000+00:00",
        "2026-12-08 10:00:00.000000Z",
    ):
        with pytest.raises(ValueError, match="canonical UTC timestamp"):
            parse_utc_us(bad_ts)


@given(
    prev_offset_us=st.integers(min_value=0, max_value=10_000_000),
    skew_us=st.integers(min_value=-5_000_000, max_value=5_000_000),
)
def test_hlc_next_is_always_strictly_greater_than_prev(
    prev_offset_us: int,
    skew_us: int,
) -> None:
    base = datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC)
    prev_dt = base + timedelta(microseconds=prev_offset_us)
    prev_ts: UtcTimestamp = format_utc_us(prev_dt)
    now_dt = prev_dt + timedelta(microseconds=skew_us)

    nxt = hlc_next(now_dt, prev_ts)
    assert nxt > prev_ts
    assert format_utc_us(parse_utc_us(nxt)) == nxt
    assert parse_utc_us(nxt) >= now_dt


@given(a=_VV_STRATEGY, b=_VV_STRATEGY, c=_VV_STRATEGY)
def test_version_vector_merge_forms_join_semilattice(
    a: dict[str, int],
    b: dict[str, int],
    c: dict[str, int],
) -> None:
    # Pass raw dicts directly (including zero entries) to verify functions self-canonicalize
    assert vv_eq(vv_merge(a, b), vv_merge(b, a))
    assert vv_eq(vv_merge(vv_merge(a, b), c), vv_merge(a, vv_merge(b, c)))
    assert vv_eq(vv_merge(a, a), a)
    merged = vv_merge(a, b)
    assert vv_leq(a, merged)
    assert vv_leq(b, merged)
    assert loads_vv(dumps_vv(merged)) == merged


@given(
    bad_val=st.one_of(st.booleans(), st.integers(max_value=-1)),
)
def test_version_vector_rejects_booleans_and_negative_counters_everywhere(
    bad_val: int | bool,
) -> None:
    bad_vv = cast(dict[str, int], {"win#1": bad_val})
    with pytest.raises(ValueError, match=r"not bool|between 0"):
        canonical_vv(bad_vv)
    with pytest.raises(ValueError, match=r"not bool|between 0"):
        vv_inc(bad_vv, "win#1")
    with pytest.raises(ValueError, match=r"not bool|between 0"):
        vv_merge(bad_vv, {})
    with pytest.raises(ValueError, match=r"not bool|between 0"):
        vv_leq({}, bad_vv)
    with pytest.raises(ValueError, match=r"not bool|between 0"):
        vv_eq({}, bad_vv)
    with pytest.raises(ValueError, match=r"not bool|between 0"):
        dot_seen("win#1", cast(int, bad_val), {})


def test_version_vector_dot_and_json_validation() -> None:
    v1 = vv_inc({}, "win#1")
    v2 = vv_inc(v1, "ios#1")
    assert vv_strict_lt(v1, v2)
    assert vv_get(v2, "win#1") == 1
    assert vv_get(v2, "missing") == 0
    assert dot_seen("win#1", 1, v2)
    assert not dot_seen("win#1", 2, v2)
    assert dot_seen("", 0, {})

    with pytest.raises(ValueError, match="seq == 0"):
        dot_seen("", 1, {})
    with pytest.raises(ValueError, match="seq >= 1"):
        dot_seen("win#1", 0, {})
    with pytest.raises(ValueError, match="non-empty"):
        vv_get(v2, "")

    for bad_json in ("[]", '{"a": true}', '{"a": -1}', '{"": 0}', '{"": 1}', '{"a": "1"}'):
        with pytest.raises(ValueError, match=r"version_json|between 0|not bool|non-empty"):
            loads_vv(bad_json)


def test_domain_error_hierarchy() -> None:
    for err_cls in (ValidationError, NotFoundError, ConflictError, InvalidTransitionError):
        err = err_cls("boom")
        assert isinstance(err, DomainError)
        assert err.code


@given(
    epoch_ns=st.one_of(
        st.integers(min_value=-(2**63), max_value=2**63 - 1),
        st.sampled_from([-(10**30), -86_400_000_000_000, -1, 0, 1_796_724_000_123_456_789, 10**30]),
    )
)
def test_epoch_ns_to_utc_handles_all_int64_and_extreme_values_without_crash(epoch_ns: int) -> None:
    clamp_max = datetime(2026, 12, 8, 12, 0, 5, tzinfo=UTC)
    dt = epoch_ns_to_utc(epoch_ns)
    assert dt.tzinfo == UTC
    assert format_utc_us(dt)  # Always produces valid canonical 4-digit-year UTC string

    clamped = epoch_ns_to_utc(epoch_ns, clamp_max=clamp_max)
    assert clamped <= clamp_max
    assert clamped >= datetime(1970, 1, 1, tzinfo=UTC)


def test_epoch_ns_to_utc_exact_microsecond_precision_and_validation() -> None:
    # Exact 61-bit epoch_ns where float64 division loses microsecond precision
    target = datetime(2026, 12, 8, 12, 34, 56, 987654, tzinfo=UTC)
    epoch_ns = (
        int((target - datetime(1970, 1, 1, tzinfo=UTC)) // timedelta(microseconds=1)) * 1_000 + 789
    )
    assert epoch_ns_to_utc(epoch_ns) == target

    with pytest.raises(TypeError, match="not bool"):
        epoch_ns_to_utc(cast(int, True))

    naive = datetime(2026, 12, 8, 12, 0, 0, tzinfo=UTC).replace(tzinfo=None)
    with pytest.raises(ValueError, match="Naive clamp_max"):
        epoch_ns_to_utc(epoch_ns, clamp_max=naive)


def test_shared_validation_helpers_and_vv_hardening() -> None:
    assert normalize_lf("a\r\nb\rc\n") == "a\nb\nc\n"
    assert require_valid_utf8("你好 🌍", "msg") == "你好 🌍"
    assert require_identifier("win#abc", "id") == "win#abc"
    assert require_sqlite_non_neg_int(0, "seq") == 0
    assert require_sqlite_non_neg_int(SQLITE_INT64_MAX, "seq") == SQLITE_INT64_MAX

    with pytest.raises(ValueError, match="valid UTF-8"):
        require_valid_utf8("bad\ud800", "msg")
    for bad_id in ("", "   ", " win#1", "win#1 ", "win\ud800"):
        with pytest.raises(ValueError, match=r"non-empty|valid UTF-8"):
            require_identifier(bad_id, "actor")
    for bad_int in (True, False, -1, 1.5, "1", SQLITE_INT64_MAX + 1):
        with pytest.raises(ValueError, match=r"not bool|between 0"):
            require_sqlite_non_neg_int(bad_int, "seq")

    assert require_ascii_device_prefix("win-dev_01.a") == "win-dev_01.a"
    for bad_prefix in ("", "   ", " win", "win ", "win 1", "win#1", "电脑", "win\ud800", "win\n"):
        with pytest.raises(ValueError, match="printable ASCII"):
            require_ascii_device_prefix(bad_prefix)

    t0 = format_utc_us(datetime(2026, 12, 8, 10, 0, 0, tzinfo=UTC))
    t_exact = format_utc_us(datetime(2026, 12, 8, 10, 15, 0, tzinfo=UTC))
    t_over = format_utc_us(datetime(2026, 12, 8, 10, 15, 0, 1, tzinfo=UTC))
    assert not utc_abs_diff_exceeds(t0, t_exact, 900)
    assert not utc_abs_diff_exceeds(t_exact, t0, 900)
    assert utc_abs_diff_exceeds(t0, t_over, 900)
    assert utc_abs_diff_exceeds(t_over, t0, 900)
    with pytest.raises(ValueError, match="max_seconds"):
        utc_abs_diff_exceeds(t0, t0, -1)
    with pytest.raises(ValueError, match="max_seconds"):
        utc_abs_diff_exceeds(t0, t0, cast(int, True))

    for bad_actor in ("", "   ", " win#1 ", "win\ud800"):
        with pytest.raises(ValueError, match=r"non-empty|valid UTF-8"):
            canonical_vv({bad_actor: 1})
    with pytest.raises(ValueError, match="between 0"):
        canonical_vv({"win#1": SQLITE_INT64_MAX + 1})


def test_shared_occ_expected_version_snapshot_and_verification() -> None:
    win = InstanceId("win#inst1")
    other = InstanceId("win#inst2")
    ts = format_utc_us(datetime(2026, 12, 14, 12, 0, 0, tzinfo=UTC))

    # Valid constructors
    v_abs = ExpectedVersion.absent(win)
    v_act = ExpectedVersion.active(win, 5)
    v_del = ExpectedVersion.deleted(win, 7)
    assert (v_abs.state, v_abs.sync_seq) == ("absent", 0)
    assert (v_act.state, v_act.sync_seq) == ("active", 5)
    assert (v_del.state, v_del.sync_seq) == ("deleted", 7)

    # Invalid ExpectedVersion invariants
    with pytest.raises(ValueError, match="must be 0"):
        ExpectedVersion(instance_id=win, state="absent", sync_seq=1)
    with pytest.raises(ValueError, match=">= 1"):
        ExpectedVersion(instance_id=win, state="active", sync_seq=0)
    with pytest.raises(ValueError, match=">= 1"):
        ExpectedVersion(instance_id=win, state="deleted", sync_seq=0)
    with pytest.raises(ValueError, match="not bool"):
        ExpectedVersion(instance_id=win, state="active", sync_seq=cast(int, True))
    with pytest.raises(ValueError, match="between 0"):
        ExpectedVersion(instance_id=win, state="active", sync_seq=-1)
    with pytest.raises(ValueError, match="between 0"):
        ExpectedVersion(instance_id=win, state="active", sync_seq=SQLITE_INT64_MAX + 1)
    with pytest.raises(ValueError, match="non-empty"):
        ExpectedVersion.absent(InstanceId(" "))

    # Valid VersionSnapshots
    snap_abs = VersionSnapshot(
        resource_type="diary",
        resource_id="2026-12-14",
        instance_id=win,
        state="absent",
        sync_seq=0,
    )
    snap_act = VersionSnapshot(
        resource_type="diary",
        resource_id="2026-12-14",
        instance_id=win,
        state="active",
        sync_seq=5,
        latest={"dummy": True},
    )
    snap_del = VersionSnapshot(
        resource_type="diary",
        resource_id="2026-12-14",
        instance_id=win,
        state="deleted",
        sync_seq=7,
        deleted_at=ts,
    )
    assert snap_abs.to_expected_version() == v_abs
    assert snap_act.to_expected_version() == v_act
    assert snap_del.to_expected_version() == v_del

    # Invalid VersionSnapshot & ResourceNotFoundError invariants
    with pytest.raises(ValueError, match="sync_seq == 0"):
        VersionSnapshot(
            resource_type="diary",
            resource_id="2026-12-14",
            instance_id=win,
            state="absent",
            sync_seq=1,
        )
    with pytest.raises(ValueError, match="non-null deleted_at"):
        VersionSnapshot(
            resource_type="diary",
            resource_id="2026-12-14",
            instance_id=win,
            state="deleted",
            sync_seq=7,
            deleted_at=None,
        )
    with pytest.raises(ValueError, match=r"absent.*deleted"):
        ResourceNotFoundError("nope", snapshot=snap_act)
    err_404 = ResourceNotFoundError("missing", snapshot=snap_del)
    assert isinstance(err_404, NotFoundError)
    assert err_404.snapshot == snap_del

    # verify_expected_version: matches succeed
    verify_expected_version(expected=v_abs, actual=snap_abs)
    verify_expected_version(expected=v_act, actual=snap_act)
    verify_expected_version(expected=v_del, actual=snap_del)

    # Instance mismatch takes priority even for absent(0) and matching state/seq
    with pytest.raises(StaleVersionError) as inst_err:
        verify_expected_version(expected=ExpectedVersion.absent(other), actual=snap_abs)
    assert isinstance(inst_err.value, ConflictError)
    assert inst_err.value.code == "INSTANCE_MISMATCH"
    assert inst_err.value.actual == snap_abs

    # Same instance, state or seq mismatch -> STALE_VERSION
    with pytest.raises(StaleVersionError) as stale_err:
        verify_expected_version(expected=ExpectedVersion.absent(win), actual=snap_del)
    assert stale_err.value.code == "STALE_VERSION"
    assert stale_err.value.actual == snap_del

    with pytest.raises(StaleVersionError) as stale_seq_err:
        verify_expected_version(expected=ExpectedVersion.active(win, 4), actual=snap_act)
    assert stale_seq_err.value.code == "STALE_VERSION"
    assert stale_seq_err.value.actual.latest == {"dummy": True}
