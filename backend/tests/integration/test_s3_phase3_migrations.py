from __future__ import annotations

import sqlite3
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings
from lifeprism.shared import format_utc_us


class _MutableClock:
    def __init__(self) -> None:
        self._now = datetime(2026, 12, 30, 10, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def _build_container(tmp_path: Path, name: str, clk: _MutableClock) -> AppContainer:
    settings = Settings.for_testing(tmp_path / name, device_prefix="win")
    return AppContainer.build(settings, clock=clk, enable_diary_mirror=False)


def test_phase3_migration_0026_positive_and_negative_ddl_invariants(tmp_path: Path) -> None:
    """Verify all 8 Phase 3 local-only tables and sync_deferred_rows.peer_instance_id constraints."""
    clk = _MutableClock()
    now = str(format_utc_us(clk.now_utc()))
    vid = "a" * 32
    slot = "b" * 32
    fp = "1" * 64
    dig = "2" * 64
    sha = "3" * 64

    with _build_container(tmp_path, "ddl", clk) as app:
        with app.db.read() as conn:
            # Verify migration 26 applied and sync_deferred_rows has peer_instance_id.
            versions = [m.version for m in app.db.applied_migrations()]
            assert 26 in versions
            cols = {
                str(r["name"])
                for r in conn.execute("PRAGMA table_info(sync_deferred_rows)").fetchall()
            }
            assert "peer_instance_id" in cols

            tables = {
                str(r["name"])
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table'"
                ).fetchall()
            }
            expected_tables = {
                "s3_sync_state",
                "s3_roster_checkpoints",
                "s3_device_cursors",
                "s3_outbox_commits",
                "s3_blob_tasks",
                "s3_blob_pins",
                "s3_uploaded_blobs",
                "s3_backup_verifications",
            }
            assert expected_tables.issubset(tables)

        # ---- Positive DDL assertions (all 12 legal shapes) ----
        with app.db.transaction() as conn:
            # 1. s3_sync_state singleton UNCONFIGURED -> READY valid row (with matching capability probe & key_ref)
            conn.execute(
                """INSERT INTO s3_sync_state (
                       id, config_revision, bucket_fingerprint, probe_config_revision,
                       probe_bucket_fingerprint, vault_id, local_slot_id,
                       local_role, primary_term, init_state, key_ref, read_only_restore_only,
                       backup_status, updated_at
                   ) VALUES (1, 1, ?, 1, ?, ?, ?, 'windows_primary', 1, 'READY', 'k1', 0, 'unconfigured', ?)""",
                (fp, fp, vid, slot, now),
            )
            # 2. s3_roster_checkpoints valid row
            conn.execute(
                """INSERT INTO s3_roster_checkpoints (
                       vault_id, bucket_fingerprint, roster_generation, roster_digest,
                       primary_term, active_primary_slot_id, verified_roster_json, roster_etag, updated_at
                   ) VALUES (?, ?, 1, ?, 1, ?, '{"ok":1}', '"etag-1"', ?)""",
                (vid, fp, dig, slot, now),
            )
            # 3. s3_device_cursors: observed_head_kind='none'
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_generation, observed_through_seq,
                       applied_through_seq, updated_at
                   ) VALUES (?, ?, 'win#1', 'none', 0, 0, 0, ?)""",
                (vid, "c" * 32, now),
            )
            # 4. s3_device_cursors: observed_head_kind='manifest' with through_seq=0 (empty rename)
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_etag, observed_manifest_generation,
                       observed_manifest_digest, observed_through_seq,
                       cached_manifest_json, applied_through_seq, updated_at
                   ) VALUES (?, ?, 'ios#1', 'manifest', '"e1"', 1, ?, 0, '{}', 0, ?)""",
                (vid, "d" * 32, dig, now),
            )
            # 5. s3_device_cursors: observed_head_kind='manifest' equal-height (applied == observed)
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_etag, observed_manifest_generation,
                       observed_manifest_digest, observed_through_seq,
                       observed_commit_id, observed_commit_digest, cached_manifest_json,
                       applied_through_seq, applied_commit_id, applied_commit_digest, updated_at
                   ) VALUES (?, ?, 'ios#2', 'manifest', '"e2"', 2, ?, 5, 'c5', ?, '{}', 5, 'c5', ?, ?)""",
                (vid, "e" * 32, dig, dig, dig, now),
            )
            # 6. s3_device_cursors: observed_head_kind='final_checkpoint' (retired first-time restore)
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_generation, observed_through_seq,
                       observed_commit_id, observed_commit_digest,
                       applied_through_seq, updated_at
                   ) VALUES (?, ?, 'win#old', 'final_checkpoint', 0, 9, 'c9', ?, 0, ?)""",
                (vid, "f" * 32, dig, now),
            )
            # 7. s3_outbox_commits: genesis data WAL
            conn.execute(
                """INSERT INTO s3_outbox_commits (
                       wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                       wal_kind, is_initial_manifest, expected_manifest_generation,
                       target_manifest_generation, target_commit_id, target_commit_digest,
                       from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                       frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                       segments_manifest_json, required_blobs_json, state, created_at, updated_at
                   ) VALUES (
                       'wal-1', ?, ?, ?, 1, 'data', 1, 0, 1, 'c1', ?, 0, 3, 'PC',
                       'wal-1/manifest.lpe', ?, '[]', '[]', 'CONFIRMED', ?, ?
                   )""",
                (vid, fp, slot, dig, sha, now, now),
            )
            # 8. s3_outbox_commits: non-genesis metadata_only pure rename WAL (from == through)
            conn.execute(
                """INSERT INTO s3_outbox_commits (
                       wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                       wal_kind, is_initial_manifest, expected_manifest_etag,
                       expected_manifest_bytes_sha256, expected_manifest_generation,
                       target_manifest_generation, prev_commit_id, prev_commit_digest,
                       target_commit_id, target_commit_digest,
                       from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                       frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                       segments_manifest_json, required_blobs_json, state, created_at, updated_at
                   ) VALUES (
                       'wal-2', ?, ?, ?, 1, 'metadata_only', 0, '"etag-1"', ?, 1, 2,
                       'c1', ?, 'c1', ?, 3, 3, 'PC-Renamed',
                       'wal-2/manifest.lpe', ?, '[]', '[]', 'PREPARED', ?, ?
                   )""",
                (vid, fp, slot, sha, dig, dig, sha, now, now),
            )
            # 9. s3_blob_tasks upload & download
            conn.execute(
                """INSERT INTO s3_blob_tasks (
                       task_id, vault_id, bucket_fingerprint, direction, partition,
                       plain_sha256, expected_size, blinded_rel_key, uploaded_parts_json,
                       bytes_transferred, state, created_at, updated_at
                   ) VALUES ('t1', ?, ?, 'upload', 'media', ?, 128, 'blobs/x.lpb', '[]', 0, 'pending', ?, ?)""",
                (vid, fp, sha, now, now),
            )
            # 10. s3_blob_pins wal_staging + business_row
            conn.execute(
                """INSERT INTO s3_blob_pins (
                       pin_id, vault_id, direction, partition, plain_sha256, expected_size,
                       owner_kind, owner_id, ref_version, state, created_at, updated_at
                   ) VALUES ('p1', ?, 'upload', 'session_snapshot', ?, 64, 'wal_staging', 'wal-2', 'rv1', 'active', ?, ?)""",
                (vid, sha, now, now),
            )
            # 11. s3_uploaded_blobs
            conn.execute(
                """INSERT INTO s3_uploaded_blobs (
                       vault_id, bucket_fingerprint, partition, plain_sha256, blinded_rel_key,
                       plain_size, ciphertext_size, remote_etag, full_verified, full_verified_at,
                       last_verified_at
                   ) VALUES (?, ?, 'media', ?, 'blobs/x.lpb', 128, 192, '"eb1"', 1, ?, ?)""",
                (vid, fp, sha, now, now),
            )
            # 12. s3_backup_verifications (both complete=1/reason=NULL and complete=0/reason!=NULL)
            conn.execute(
                """INSERT INTO s3_backup_verifications (
                       verification_id, vault_id, bucket_fingerprint, roster_generation,
                       roster_digest, checkpoint_kind, checkpoint_id, commit_digest,
                       slot_checkpoints_json, history_segments_verified, history_chain_complete,
                       required_blobs_digest, required_blob_count, verified_blob_count,
                       missing_blob_count, corrupt_blob_count, missing_blobs_json,
                       is_complete, invalidation_reason, verified_at
                   ) VALUES ('v1', ?, ?, 1, ?, 'commit', 'c1', ?, '{}', 1, 1, ?, 1, 1, 0, 0, '[]', 1, NULL, ?)""",
                (vid, fp, dig, dig, dig, now),
            )
            conn.execute(
                """INSERT INTO s3_backup_verifications (
                       verification_id, vault_id, bucket_fingerprint, roster_generation,
                       roster_digest, checkpoint_kind, checkpoint_id, commit_digest,
                       slot_checkpoints_json, history_segments_verified, history_chain_complete,
                       required_blobs_digest, required_blob_count, verified_blob_count,
                       missing_blob_count, corrupt_blob_count, missing_blobs_json,
                       is_complete, invalidation_reason, verified_at
                   ) VALUES ('v2', ?, ?, 1, ?, 'commit', 'c1', ?, '{}', 1, 1, ?, 1, 0, 1, 0, '[]', 0, 'LOCAL_WRITE', ?)""",
                (vid, fp, dig, dig, dig, now),
            )

        # ---- Negative DDL assertions (10 illegal mutations rejected by CHECK/UNIQUE) ----
        # N1: s3_sync_state singleton id != 1
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                "INSERT INTO s3_sync_state (id, config_revision, updated_at) VALUES (2, 1, ?)",
                (now,),
            )

        # N2: s3_device_cursors equal-height fork (applied_through_seq == observed_through_seq but commit_id differs)
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_etag, observed_manifest_generation,
                       observed_manifest_digest, observed_through_seq,
                       observed_commit_id, observed_commit_digest, cached_manifest_json,
                       applied_through_seq, applied_commit_id, applied_commit_digest, updated_at
                   ) VALUES (?, ?, 'ios#bad', 'manifest', '"e"', 2, ?, 5, 'c5', ?, '{}', 5, 'c5-fork', ?, ?)""",
                (vid, "9" * 32, dig, dig, dig, now),
            )

        # N3: s3_device_cursors applied > observed
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_etag, observed_manifest_generation,
                       observed_manifest_digest, observed_through_seq,
                       observed_commit_id, observed_commit_digest, cached_manifest_json,
                       applied_through_seq, applied_commit_id, applied_commit_digest, updated_at
                   ) VALUES (?, ?, 'ios#bad2', 'manifest', '"e"', 2, ?, 5, 'c5', ?, '{}', 6, 'c6', ?, ?)""",
                (vid, "8" * 32, dig, dig, dig, now),
            )

        # N4: s3_device_cursors final_checkpoint with observed_through_seq = 0 and non-null commit_id
        # (Explicit genesis (0, NULL, NULL) became legal in Migration 0027 for seq-0 retired slots.)
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_device_cursors (
                       vault_id, slot_id, instance_id, observed_head_kind,
                       observed_manifest_generation, observed_through_seq,
                       observed_commit_id, observed_commit_digest,
                       applied_through_seq, updated_at
                   ) VALUES (?, ?, 'win#bad', 'final_checkpoint', 0, 0, 'c0', ?, 0, ?)""",
                (vid, "7" * 32, dig, now),
            )

        # N5: s3_outbox_commits second active WAL in same (vault_id, slot_id) blocked by partial unique index
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_outbox_commits (
                       wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                       wal_kind, is_initial_manifest, expected_manifest_etag,
                       expected_manifest_bytes_sha256, expected_manifest_generation,
                       target_manifest_generation, prev_commit_id, prev_commit_digest,
                       target_commit_id, target_commit_digest,
                       from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                       frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                       segments_manifest_json, required_blobs_json, state, created_at, updated_at
                   ) VALUES (
                       'wal-3', ?, ?, ?, 1, 'data', 0, '"etag-1"', ?, 1, 2,
                       'c1', ?, 'c2', ?, 3, 4, 'PC',
                       'wal-3/manifest.lpe', ?, '[]', '[]', 'PREPARED', ?, ?
                   )""",
                (vid, fp, slot, sha, dig, dig, sha, now, now),
            )

        # N6: s3_outbox_commits is_initial_manifest=1 with expected_manifest_generation != 0
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_outbox_commits (
                       wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                       wal_kind, is_initial_manifest, expected_manifest_generation,
                       target_manifest_generation, target_commit_id, target_commit_digest,
                       from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                       frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                       segments_manifest_json, required_blobs_json, state, created_at, updated_at
                   ) VALUES (
                       'wal-bad-gen', ?, ?, ?, 1, 'data', 1, 1, 2, 'c2', ?, 0, 1, 'PC',
                       'wal-bad/manifest.lpe', ?, '[]', '[]', 'CONFIRMED', ?, ?
                   )""",
                (vid, fp, "c" * 32, dig, sha, now, now),
            )

        # N7: s3_outbox_commits data WAL with through_seq_inclusive <= from_seq_exclusive
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_outbox_commits (
                       wal_id, vault_id, bucket_fingerprint, slot_id, primary_term,
                       wal_kind, is_initial_manifest, expected_manifest_generation,
                       target_manifest_generation, target_commit_id, target_commit_digest,
                       from_seq_exclusive, through_seq_inclusive, frozen_device_name,
                       frozen_manifest_rel_path, frozen_manifest_bytes_sha256,
                       segments_manifest_json, required_blobs_json, state, created_at, updated_at
                   ) VALUES (
                       'wal-bad-width', ?, ?, ?, 1, 'data', 1, 0, 1, 'c1', ?, 5, 5, 'PC',
                       'wal-bad/manifest.lpe', ?, '[]', '[]', 'CONFIRMED', ?, ?
                   )""",
                (vid, fp, "d" * 32, dig, sha, now, now),
            )

        # N8: s3_blob_pins download pin with owner_kind='wal_staging' forbidden
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_blob_pins (
                       pin_id, vault_id, direction, partition, plain_sha256, expected_size,
                       owner_kind, owner_id, ref_version, state, created_at, updated_at
                   ) VALUES ('p-bad', ?, 'download', 'media', ?, 10, 'wal_staging', 'w1', 'rv', 'active', ?, ?)""",
                (vid, sha, now, now),
            )

        # N9: s3_backup_verifications is_complete=1 with non-null invalidation_reason
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_backup_verifications (
                       verification_id, vault_id, bucket_fingerprint, roster_generation,
                       roster_digest, checkpoint_kind, checkpoint_id, commit_digest,
                       slot_checkpoints_json, history_segments_verified, history_chain_complete,
                       required_blobs_digest, required_blob_count, verified_blob_count,
                       missing_blob_count, corrupt_blob_count, missing_blobs_json,
                       is_complete, invalidation_reason, verified_at
                   ) VALUES ('v-bad1', ?, ?, 1, ?, 'commit', 'c1', ?, '{}', 1, 1, ?, 0, 0, 0, 0, '[]', 1, 'BAD', ?)""",
                (vid, fp, dig, dig, dig, now),
            )

        # N10: s3_backup_verifications is_complete=0 with NULL invalidation_reason
        with pytest.raises(sqlite3.IntegrityError), app.db.transaction() as conn:
            conn.execute(
                """INSERT INTO s3_backup_verifications (
                       verification_id, vault_id, bucket_fingerprint, roster_generation,
                       roster_digest, checkpoint_kind, checkpoint_id, commit_digest,
                       slot_checkpoints_json, history_segments_verified, history_chain_complete,
                       required_blobs_digest, required_blob_count, verified_blob_count,
                       missing_blob_count, corrupt_blob_count, missing_blobs_json,
                       is_complete, invalidation_reason, verified_at
                   ) VALUES ('v-bad2', ?, ?, 1, ?, 'commit', 'c1', ?, '{}', 1, 1, ?, 0, 0, 0, 0, '[]', 0, NULL, ?)""",
                (vid, fp, dig, dig, dig, now),
            )
