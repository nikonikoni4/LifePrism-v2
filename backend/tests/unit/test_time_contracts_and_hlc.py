from __future__ import annotations

import json
from datetime import UTC, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, cast

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    InstanceId,
    UtcTimestamp,
    format_utc_us,
    hlc_next,
    merge_lww_row,
    normalize_utc_us,
    parse_local_date,
    parse_utc_us,
)

_FIXTURE_PATH = (
    Path(__file__).resolve().parents[3] / "contracts" / "fixtures" / "time_canonical_v1.json"
)


class _MutableClock:
    def __init__(self, initial: datetime) -> None:
        self.current = initial

    def now_utc(self) -> datetime:
        return self.current


def test_cross_language_time_golden_fixture() -> None:
    """Backend parsers/normalizers must match contracts/fixtures/time_canonical_v1.json 100%."""
    raw = cast(dict[str, Any], json.loads(_FIXTURE_PATH.read_text(encoding="utf-8")))
    assert raw["fixture_version"] == 1

    for valid_utc in cast(list[str], raw["canonical_utc_valid"]):
        dt = parse_utc_us(valid_utc)
        assert format_utc_us(dt) == valid_utc

    for invalid_utc in cast(list[str], raw["canonical_utc_invalid"]):
        with pytest.raises(ValueError, match=r"."):
            parse_utc_us(invalid_utc)

    for case in cast(list[dict[str, str]], raw["offset_iso_normalize"]):
        assert normalize_utc_us(case["input"]) == UtcTimestamp(case["expected_utc"])

    for invalid_offset in cast(list[str], raw["offset_iso_invalid"]):
        with pytest.raises(ValueError, match=r"."):
            normalize_utc_us(invalid_offset)

    for valid_date in cast(list[str], raw["local_date_valid"]):
        assert str(parse_local_date(valid_date)) == valid_date

    for invalid_date in cast(list[str], raw["local_date_invalid"]):
        with pytest.raises(ValueError, match=r"."):
            parse_local_date(invalid_date)


@settings(max_examples=80, deadline=None)
@given(
    epoch_us=st.integers(min_value=0, max_value=253_370_764_800_000_000),
    offset_minutes=st.integers(min_value=-12 * 60, max_value=14 * 60),
)
def test_normalize_utc_us_roundtrips_arbitrary_timezone_offsets(
    epoch_us: int,
    offset_minutes: int,
) -> None:
    utc_dt = datetime(1970, 1, 1, tzinfo=UTC) + timedelta(microseconds=epoch_us)
    tz = timezone(timedelta(minutes=offset_minutes))
    local_iso = utc_dt.astimezone(tz).isoformat()
    canonical = normalize_utc_us(local_iso)
    assert canonical == format_utc_us(utc_dt)
    assert parse_utc_us(canonical) == utc_dt


@settings(max_examples=80, deadline=None)
@given(
    start_us=st.integers(min_value=1_700_000_000_000_000, max_value=1_900_000_000_000_000),
    skews_seconds=st.lists(
        st.integers(min_value=-900, max_value=900),
        min_size=2,
        max_size=12,
    ),
)
def test_hlc_next_is_strictly_monotonic_under_clock_skew_and_rollbacks(
    start_us: int,
    skews_seconds: list[int],
) -> None:
    base = datetime(1970, 1, 1, tzinfo=UTC) + timedelta(microseconds=start_us)
    prev = format_utc_us(base)
    for skew in skews_seconds:
        wall = base + timedelta(seconds=skew)
        nxt = hlc_next(wall, prev)
        assert nxt > prev
        assert parse_utc_us(nxt) > parse_utc_us(prev)
        prev = nxt


def test_values_independent_preset_seeding_never_resurrects_deleted_preset(tmp_path: Path) -> None:
    """Device A deletes a preset at 10:05; Device B seeds presets at 10:10 -> LWW keeps A's delete."""
    t_a_seed = datetime(2026, 6, 1, 10, 0, 0, tzinfo=UTC)
    t_a_del = datetime(2026, 6, 1, 10, 5, 0, tzinfo=UTC)
    t_b_seed = datetime(2026, 6, 1, 10, 10, 0, tzinfo=UTC)

    clock_a = _MutableClock(t_a_seed)
    clock_b = _MutableClock(t_b_seed)

    with (
        AppContainer.build(
            Settings.for_testing(tmp_path / "dev_a", device_prefix="winA"),
            clock=clock_a,
            enable_diary_mirror=False,
        ) as dev_a,
        AppContainer.build(
            Settings.for_testing(tmp_path / "dev_b", device_prefix="winB"),
            clock=clock_b,
            enable_diary_mirror=False,
        ) as dev_b,
    ):
        uni_a = dev_a.values_service.get_universe()
        target_id = uni_a.values[0].value.id

        clock_a.current = t_a_del
        dev_a.values_service.delete_value(target_id)

        # Device B initializes presets 5 minutes AFTER Device A deleted target_id.
        _ = dev_b.values_service.get_universe()

        # Pull changed rows from both databases and merge via LWW.
        rows_a = dev_a.sync_store.get_changes_since(0, InstanceId("peer#other")).tables[
            "core_values"
        ]
        rows_b = dev_b.sync_store.get_changes_since(0, InstanceId("peer#other")).tables[
            "core_values"
        ]
        row_a = next(r for r in rows_a if r.pk == target_id)
        row_b = next(r for r in rows_b if r.pk == target_id)

        merged_ab, _ = merge_lww_row(row_a, row_b, dev_b.instance_id)
        merged_ba, _ = merge_lww_row(row_b, row_a, dev_a.instance_id)
        assert merged_ab.deleted_at is not None
        assert merged_ba.deleted_at is not None
        assert merged_ab.updated_at == row_a.updated_at
        assert merged_ba.updated_at == row_a.updated_at
