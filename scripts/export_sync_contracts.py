from __future__ import annotations

import argparse
import json
import sys
import tempfile
from dataclasses import asdict
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from lifeprism.adapters.sync import create_sync_app, export_canonical_sync_openapi_json
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.custom_records.domain.model import Entry, RecordField, RecordType
from lifeprism.contexts.diary.domain import deterministic_conflict_id
from lifeprism.contexts.mood.domain import serialize_tags_json
from lifeprism.contexts.sync.domain import SYNC_PROTOCOL_VERSION
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    SEED_ACTOR,
    SEED_TIMESTAMP,
    InstanceId,
    LocalDate,
    SyncRow,
    UtcTimestamp,
    sha256_bytes,
    sha256_text,
)

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CONTRACTS_DIR = REPO_ROOT / "contracts"

_SYNC_ENVELOPE_COLUMNS: dict[str, dict[str, object]] = {
    "created_at": {
        "sqlite_type": "TEXT",
        "nullable": False,
        "wire_type": "string",
        "format": "canonical_utc_us_27",
    },
    "updated_at": {
        "sqlite_type": "TEXT",
        "nullable": False,
        "wire_type": "string",
        "format": "canonical_utc_us_27_hlc",
    },
    "updated_by": {
        "sqlite_type": "TEXT",
        "nullable": False,
        "wire_type": "string",
        "format": "instance_id",
    },
    "deleted_at": {
        "sqlite_type": "TEXT",
        "nullable": True,
        "wire_type": "string|null",
        "format": "canonical_utc_us_27_hlc",
    },
    "received_from_peer": {
        "sqlite_type": "TEXT",
        "nullable": True,
        "wire_type": "string|null",
        "format": "instance_id",
        "notes": "Local echo-suppression watermark; omitted/null on freshly authored local rows.",
    },
    "sync_seq": {
        "sqlite_type": "INTEGER",
        "nullable": False,
        "wire_type": "integer",
        "format": "local_monotonic_int64",
        "notes": "Device-local strictly monotonic sequence number; never compared across devices.",
    },
}

# Authoritative per-table contract annotations cross-checked against live SQLite PRAGMA table_info
# and live registered SqliteSyncTableAdapter instances in bootstrap.py.
_TABLE_SPECS: dict[str, dict[str, Any]] = {
    "diary": {
        "pk_column": "date",
        "pk_format": "YYYY-MM-DD (local civil calendar date)",
        "merge_strategy": "diary_dvv_hlc",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "content_md": {
                "wire_type": "string",
                "format": "markdown_lf_only",
                "constraints": "LF only (no CR); empty string on tombstone",
            },
            "content_hash": {
                "wire_type": "string",
                "format": "sha256_hex_or_empty",
                "constraints": "64-char lowercase hex SHA-256 of content_md; '' on tombstone",
            },
            "word_count": {
                "wire_type": "integer",
                "format": "non_negative_int",
                "constraints": ">= 0 (0 on tombstone); receivers re-derive locally on active rows",
            },
            "dot_actor": {
                "wire_type": "string",
                "format": "instance_id_or_empty",
                "constraints": "DVV dot actor; '' on tombstone",
            },
            "dot_seq": {
                "wire_type": "integer",
                "format": "non_negative_int",
                "constraints": "DVV dot counter >= 0 (0 on tombstone)",
            },
            "version_json": {
                "wire_type": "string",
                "format": "canonical_json_object_int_values",
                "constraints": "Compact sorted JSON map {actor: positive_int}",
            },
        },
        "notes": [
            "Concurrent edits produce a deterministic diary_conflict_copies row with pk 'cf-<24hex>'.",
            "word_count is platform-derived (Swift grapheme vs Python scalar count); validate >= 0 and re-derive locally.",
        ],
    },
    "diary_conflict_copies": {
        "pk_column": "id",
        "pk_format": "cf-<24 lowercase hex>",
        "merge_strategy": "lww_extra_rank",
        "extra_rank_rule": "deleted > resolved (resolved_at != null) > unresolved",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "diary_date": {
                "wire_type": "string",
                "format": "YYYY-MM-DD",
                "constraints": "Soft reference to diary.date",
            },
            "content_md": {
                "wire_type": "string",
                "format": "markdown_lf_only",
                "constraints": "LF only; losing diary body snapshot",
            },
            "content_hash": {
                "wire_type": "string",
                "format": "sha256_hex",
                "constraints": "64-char lowercase hex SHA-256 of content_md",
            },
            "source_device": {
                "wire_type": "string",
                "format": "instance_id",
                "constraints": "Origin device of the losing branch",
            },
            "source_updated_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Original updated_at of the losing branch",
            },
            "resolved_at": {
                "wire_type": "string|null",
                "format": "canonical_utc_us_27",
                "constraints": "Null while unresolved; canonical UTC once resolved",
            },
        },
        "notes": [
            "Deterministic PK formula: 'cf-' + sha256_hex(f'{diary_date}|{content_hash}|{source_device}|{source_updated_at}')[:24].",
        ],
    },
    "mood_entries": {
        "pk_column": "id",
        "pk_format": "uuidv7",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "score": {
                "wire_type": "integer",
                "format": "int_range_0_100",
                "constraints": "0 <= score <= 100",
            },
            "mood_words_json": {
                "wire_type": "string",
                "format": "rfc8785_json_string_array",
                "constraints": "Deduplicated trimmed strings, <= 50 items, each <= 32 chars, compact JCS array",
            },
            "factors_json": {
                "wire_type": "string",
                "format": "rfc8785_json_string_array",
                "constraints": "Deduplicated trimmed strings, <= 50 items, each <= 32 chars, compact JCS array",
            },
            "content": {
                "wire_type": "string",
                "format": "text_lf_only",
                "constraints": "LF only (no CR), <= 50000 chars",
            },
            "occurred_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Canonical 27-char UTC timestamp",
            },
        },
        "notes": [
            "mood_words_json and factors_json store point-in-time tag name snapshots decoupled from lexicon tables.",
            "Both peers MUST encode JSON arrays via compact RFC 8785 JCS (never escaping '/').",
        ],
    },
    "mood_words": {
        "pk_column": "id",
        "pk_format": "preset-word-* | uuidv7",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "shared_deterministic",
        "local_only_excluded_columns": [],
        "columns": {
            "name": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "1..32 chars, trimmed",
            },
            "icon": {
                "wire_type": "string",
                "format": "ascii_identifier",
                "constraints": "^[A-Za-z0-9_-]{1,32}$",
            },
            "color": {
                "wire_type": "string",
                "format": "hex_color_lowercase",
                "constraints": "^#[0-9a-f]{6}$ (strictly lowercase hex)",
            },
            "suggested_score": {
                "wire_type": "integer",
                "format": "int_range_0_100",
                "constraints": "0 <= suggested_score <= 100",
            },
            "sort_order": {
                "wire_type": "integer",
                "format": "int64",
                "constraints": "Display sort order ASC",
            },
        },
        "notes": [
            "iOS must seed identical preset rows from contracts/fixtures/presets_v1.json using SEED_TIMESTAMP and SEED_ACTOR.",
        ],
    },
    "mood_factors": {
        "pk_column": "id",
        "pk_format": "preset-factor-* | uuidv7",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "shared_deterministic",
        "local_only_excluded_columns": [],
        "columns": {
            "name": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "1..32 chars, trimmed",
            },
            "sort_order": {
                "wire_type": "integer",
                "format": "int64",
                "constraints": "Display sort order ASC",
            },
        },
        "notes": [
            "iOS must seed identical preset rows from contracts/fixtures/presets_v1.json using SEED_TIMESTAMP and SEED_ACTOR.",
        ],
    },
    "core_values": {
        "pk_column": "id",
        "pk_format": "val-<slug_or_12hex>",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "shared_deterministic",
        "local_only_excluded_columns": [],
        "columns": {
            "roman": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 12 chars",
            },
            "keyword": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "1..40 chars, trimmed",
            },
            "english": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 40 chars",
            },
            "essence": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 500 chars",
            },
            "accent": {
                "wire_type": "string",
                "format": "hex_color_uppercase",
                "constraints": "^#[0-9A-Fa-f]{6}$ (normalized to uppercase #RRGGBB on local writes)",
            },
            "halo_rgb": {
                "wire_type": "string",
                "format": "rgb_csv",
                "constraints": "'R, G, B', <= 32 chars",
            },
            "world_x": {"wire_type": "number", "format": "finite_float64", "constraints": "finite"},
            "world_y": {"wire_type": "number", "format": "finite_float64", "constraints": "finite"},
            "world_z": {"wire_type": "number", "format": "finite_float64", "constraints": "finite"},
            "mobile_x": {
                "wire_type": "number",
                "format": "finite_float64",
                "constraints": "finite",
            },
            "mobile_y": {
                "wire_type": "number",
                "format": "finite_float64",
                "constraints": "finite",
            },
            "sort_order": {
                "wire_type": "integer",
                "format": "int64",
                "constraints": "Display sort order ASC",
            },
        },
        "notes": [
            "Deleting a core_values row cascades soft-delete to value_scenarios and value_filaments using per-row hlc_next(now_utc, child.updated_at).",
            "iOS must seed identical preset rows from contracts/fixtures/presets_v1.json using SEED_TIMESTAMP and SEED_ACTOR.",
        ],
    },
    "value_scenarios": {
        "pk_column": "id",
        "pk_format": "sc-<slug_or_12hex>",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "shared_deterministic",
        "local_only_excluded_columns": [],
        "columns": {
            "value_id": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "Soft reference to core_values.id",
            },
            "kind": {
                "wire_type": "string",
                "format": "enum",
                "constraints": "'situation' | 'role'",
            },
            "context": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 120 chars",
            },
            "commitment": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 500 chars",
            },
            "practice": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 1000 chars",
            },
            "quadrant": {
                "wire_type": "integer",
                "format": "int_range_0_3",
                "constraints": "0 <= quadrant <= 3",
            },
            "sort_order": {
                "wire_type": "integer",
                "format": "int64",
                "constraints": "Display sort order ASC",
            },
        },
        "notes": [
            "Soft reference to core_values.id; no SQLite FOREIGN KEY.",
        ],
    },
    "value_filaments": {
        "pk_column": "id",
        "pk_format": "fil-<slug_or_12hex>",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "shared_deterministic",
        "local_only_excluded_columns": [],
        "columns": {
            "from_value_id": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "Soft reference to core_values.id; != to_value_id",
            },
            "to_value_id": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "Soft reference to core_values.id; != from_value_id",
            },
            "tension": {
                "wire_type": "number",
                "format": "float_range_0_1",
                "constraints": "finite, 0.0 <= tension <= 1.0",
            },
        },
        "notes": [
            "Soft references to core_values.id; no SQLite FOREIGN KEY.",
        ],
    },
    "commitments": {
        "pk_column": "id",
        "pk_format": "cmt-<12hex>",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "content": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "1..500 chars, trimmed",
            },
            "value_label": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 120 chars; lightweight value keyword snapshot",
            },
            "status": {
                "wire_type": "string",
                "format": "enum",
                "constraints": "'active' | 'completed' | 'archived'",
            },
            "status_note": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 300 chars",
            },
        },
        "notes": [],
    },
    "custom_record_types": {
        "pk_column": "id",
        "pk_format": "quick-note | [a-zA-Z0-9_-]{1,128}",
        "merge_strategy": "lww",
        "write_authority": "bidirectional_create_manual_only",
        "blob_partition": None,
        "preset_seeding": "windows_only_wall_clock",
        "local_only_excluded_columns": [],
        "columns": {
            "name": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "1..60 chars, trimmed",
            },
            "description": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 500 chars",
            },
            "icon": {
                "wire_type": "string",
                "format": "ascii_alpha",
                "constraints": "^[a-zA-Z]{1,32}$",
            },
            "color": {
                "wire_type": "string",
                "format": "hex_color",
                "constraints": "^#[0-9a-fA-F]{6}$",
            },
            "source_kind": {
                "wire_type": "string",
                "format": "enum",
                "constraints": "'manual' | 'external'",
            },
            "archived": {
                "wire_type": "integer",
                "format": "bool_int_0_1",
                "constraints": "0 or 1",
            },
            "sort_order": {
                "wire_type": "integer",
                "format": "int_range_0_i32max",
                "constraints": "0 <= sort_order <= 2147483647",
            },
            "fields_json": {
                "wire_type": "string",
                "format": "rfc8785_json_field_def_array",
                "constraints": "Compact RFC 8785 JCS array of RecordField objects ({active, display_name, field_key, highlight, kind, unit})",
            },
        },
        "notes": [
            "Scoped mobile create authority: mobile peers may push brand-new active manual types (UUIDv7 pk, pk != 'quick-note', archived=0, all initial fields active). Modifying or deleting any existing type, or pushing external/quick-note/archived/deleted types, fails with 400 WINDOWS_ONLY_TABLE.",
            "iOS must NEVER locally seed 'quick-note'; pull it from Windows.",
        ],
    },
    "custom_records": {
        "pk_column": "id",
        "pk_format": "uuidv7 | [a-zA-Z0-9_-]{1,128}",
        "merge_strategy": "lww",
        "write_authority": "bidirectional_manual_only",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "type_id": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "Soft reference to custom_record_types.id (immutable once created)",
            },
            "source_kind": {
                "wire_type": "string",
                "format": "enum",
                "constraints": "'manual' | 'external' (mobile may only mutate 'manual')",
            },
            "occurred_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Canonical 27-char UTC timestamp",
            },
            "content_md": {
                "wire_type": "string",
                "format": "markdown",
                "constraints": "<= 100000 chars",
            },
            "value_snapshot": {
                "wire_type": "string",
                "format": "text",
                "constraints": "<= 1000 chars; lightweight ACT value/commitment snapshot",
            },
            "fields_json": {
                "wire_type": "string",
                "format": "rfc8785_json_object",
                "constraints": "Compact RFC 8785 JCS object {field_key: str|int|float} (floats use ECMAScript Number::toString: 1.0 -> 1, -0.0 -> 0)",
            },
        },
        "notes": [
            "Offline deleted-type policy: Windows accepts incoming active entries and tombstones whose custom_record_types row is soft-deleted (type stays deleted; UI displays entry as read-only deleted-type fallback, allowing view or delete only).",
            "Entries with source_kind='external' are read-only on mobile.",
        ],
    },
    "window_activity": {
        "pk_column": "id",
        "pk_format": "uuidv7",
        "merge_strategy": "lww",
        "write_authority": "windows_only",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "app": {
                "wire_type": "string",
                "format": "text_no_nul",
                "constraints": "1..260 chars, no NUL byte",
            },
            "title": {
                "wire_type": "string",
                "format": "text_no_nul",
                "constraints": "0..4096 chars, no NUL byte",
            },
            "started_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Half-open interval start < ended_at",
            },
            "ended_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Half-open interval end > started_at",
            },
        },
        "notes": [
            "Windows-only authority: iOS displays read-only timelines/statistics; mobile pushes fail with 400 WINDOWS_ONLY_TABLE.",
            "Windows screen_captures are strictly local-only and never synced.",
        ],
    },
    "activity_categories": {
        "pk_column": "id",
        "pk_format": "cat-* | subcat-* | uuidv7",
        "merge_strategy": "lww",
        "write_authority": "windows_only",
        "blob_partition": None,
        "preset_seeding": "windows_only_wall_clock",
        "local_only_excluded_columns": ["enabled"],
        "columns": {
            "parent_id": {
                "wire_type": "string|null",
                "format": "identifier",
                "constraints": "Null for top-level category; soft reference to activity_categories.id for subcategory",
            },
            "name": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "Non-empty category display name",
            },
            "color": {
                "wire_type": "string",
                "format": "hex_color",
                "constraints": "Category display color string",
            },
        },
        "notes": [
            "Windows-only authority: mobile pushes fail with 400 WINDOWS_ONLY_TABLE.",
            "Column 'enabled' is a Windows-only local AI classification preference and is excluded from SyncRow payload.",
            "iOS must NEVER locally seed default activity_categories; pull them from Windows and sort deterministically by (created_at ASC, id ASC).",
        ],
    },
    "activity_labels": {
        "pk_column": "id",
        "pk_format": "uuidv7 (matches window_activity.id)",
        "merge_strategy": "lww",
        "write_authority": "windows_only",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "category_id": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "Soft reference to activity_categories.id (top-level)",
            },
            "subcategory_id": {
                "wire_type": "string|null",
                "format": "identifier",
                "constraints": "Nullable soft reference to activity_categories.id (child)",
            },
            "source": {
                "wire_type": "string",
                "format": "enum",
                "constraints": "'model' | 'cache' | 'manual'",
            },
        },
        "notes": [
            "Windows-only authority: mobile pushes fail with 400 WINDOWS_ONLY_TABLE.",
            "Zero hard foreign keys so labels may arrive in any Sync v2 page relative to window_activity and activity_categories.",
        ],
    },
    "habit_facts": {
        "pk_column": "id",
        "pk_format": "zone | profile:<uuid> | chain:<uuid> | (day|plan):<uuid>:YYYY-MM-DD",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "body": {
                "wire_type": "string",
                "format": "json_object",
                "constraints": "Validated habit fact JSON. Only profiles and chains can be tombstoned.",
            }
        },
        "notes": [
            "Independent LWW per key. Undo is a day fact with done=0. Plans use civil effective dates."
        ],
    },
    "time_blocks": {
        "pk_column": "id",
        "pk_format": "uuidv7",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "content": {
                "wire_type": "string",
                "format": "trimmed_text",
                "constraints": "LF only (no CR), trimmed, 1..200 chars",
            },
            "started_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Half-open interval start < ended_at",
            },
            "ended_at": {
                "wire_type": "string",
                "format": "canonical_utc_us_27",
                "constraints": "Half-open interval end > started_at",
            },
            "color": {
                "wire_type": "string",
                "format": "hex_color_lowercase",
                "constraints": "^#[0-9a-f]{6}$ (strictly lowercase hex)",
            },
        },
        "notes": [
            "Standalone bidirectional time blocks (时段记录), completely decoupled from Windows window_activity and activity_categories.",
            "Never mixed into Windows computer activity overview statistics.",
        ],
    },
    "media_attachments": {
        "pk_column": "id",
        "pk_format": "uuidv7",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": "media",
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "owner_type": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "e.g. 'diary', 'mood_entry', 'custom_record'",
            },
            "owner_id": {
                "wire_type": "string",
                "format": "identifier",
                "constraints": "Soft reference to owner entity PK",
            },
            "sha256": {
                "wire_type": "string",
                "format": "sha256_hex",
                "constraints": "64-char lowercase hex SHA-256 of immutable blob",
            },
            "media_kind": {
                "wire_type": "string",
                "format": "enum",
                "constraints": "'image' | 'video' | 'audio' | 'file'",
            },
            "ext": {
                "wire_type": "string",
                "format": "ascii_ext",
                "constraints": "^[a-z0-9]{1,16}$ (lowercase, no leading dot)",
            },
            "mime_type": {
                "wire_type": "string",
                "format": "mime_type",
                "constraints": "Lowercase RFC 6838 type/subtype without parameters",
            },
            "size_bytes": {
                "wire_type": "integer",
                "format": "positive_int64",
                "constraints": "1 <= size_bytes <= max_blob_bytes",
            },
            "sort_order": {
                "wire_type": "integer",
                "format": "non_negative_int",
                "constraints": ">= 0",
            },
            "transcript_text": {
                "wire_type": "string|null",
                "format": "text_lf_only",
                "constraints": "Nullable LF-only transcript; null distinct from '' in JCS",
            },
        },
        "notes": [
            "Content-addressed immutable blobs stored under isolated media/ partition and synced via /sync/v1/blobs/*.",
        ],
    },
    "agent_documents": {
        "pk_column": "id",
        "pk_format": "'AGENTS.md' | sha256_hex(content_md) for preserved conflicts",
        "merge_strategy": "lww_with_version_vector_and_conflict_copies",
        "write_authority": "bidirectional",
        "blob_partition": None,
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "content_md": {
                "wire_type": "string",
                "format": "markdown",
                "constraints": "LF, no NUL, <= 32768 Unicode scalars",
            },
            "version_json": {
                "wire_type": "string",
                "format": "version_vector",
                "constraints": "canonical, includes updated_by",
            },
        },
        "notes": ["Only the active document is injected. Empty text clears it."],
    },
    "chat_session_files": {
        "pk_column": "id",
        "pk_format": "'default' | canonical lowercase UUIDv4",
        "merge_strategy": "lww",
        "write_authority": "bidirectional",
        "blob_partition": "session_snapshots",
        "preset_seeding": "none",
        "local_only_excluded_columns": [],
        "columns": {
            "trace_id": {
                "wire_type": "string",
                "format": "uuid_v4_lowercase",
                "constraints": "36-char lowercase UUID naming <trace_id>.jsonl",
            },
            "sha256": {
                "wire_type": "string",
                "format": "sha256_hex",
                "constraints": "64-char lowercase hex SHA-256 of immutable JSONL snapshot",
            },
            "size_bytes": {
                "wire_type": "integer",
                "format": "positive_int64",
                "constraints": "1 <= size_bytes <= max_blob_bytes",
            },
            "format_version": {
                "wire_type": "integer",
                "format": "const_1",
                "constraints": "Must equal 1 (myagent JSONL v1)",
            },
        },
        "notes": [
            "Bidirectional chat sync: both Windows and iOS author full turns and publish immutable snapshots under isolated session/snapshots/ partition.",
            "Live mutable file lives in session/chat/<trace_id>.jsonl; divergent LWW losers are archived locally under session/conflicts/<trace_id>/<sha256>.jsonl and never re-synced.",
            "Local SQLite chat_* projection/monitoring/action tables are strictly device-local and rebuilt from the installed JSONL file.",
        ],
    },
}

_CHAT_SESSION_JSONL_V1_CONTRACT: dict[str, Any] = {
    "format_version": 1,
    "encoding": "UTF-8 with LF (0x0A) line terminator on every line including final line",
    "line_1_meta_data": {
        "required_fields": {
            "type": "meta_data",
            "format_version": 1,
            "session_id": "36-char lowercase UUID (matches chat_session_files.trace_id)",
            "cwd": "Must be '.' (never disclose device filesystem paths)",
            "name": "UTF-8 session display title",
            "created_at": "Canonical 27-char UTC timestamp",
            "updated_at": "Canonical 27-char UTC timestamp (refreshed on append)",
            "parent_session_id": "null or UUID",
            "extra": {"lifeprism": {"version": 1, "session_id": "'default' or logical UUID"}},
        },
    },
    "allowed_event_types": [
        "agent/error-handle",
        "agent/grant",
        "assistant/message",
        "compaction/end",
        "compaction/start",
        "compaction/summary",
        "llm/retry",
        "request/header",
        "step/end",
        "step/start",
        "text-chunk",
        "tool/call",
        "tool/result",
        "turn/end",
        "turn/start",
        "user/message",
    ],
    "event_invariants": [
        "seq starts at 1 and increments strictly contiguously; text-chunk spans len(source_event_seqs) sequence numbers.",
        "Non-compaction events carry 1-based turn index matching sequential completed/failed/interrupted runs.",
        "Every non-text-chunk event carries a 36-char lowercase UUID in 'uuid' and canonical 27-char UTC 'timestamp'.",
        "turn/start.data.extra.lifeprism carries {run_id, retry_of, created_at, question, reference}; run_id matches ^[a-zA-Z0-9_-]{1,64}$ and is unique across the file.",
        "Optional turn/start.data.extra.lifeprism.image_ids lists at most 4 distinct ordered lowercase UUIDs for chat media owned by the logical session. Nonempty image_ids require image_scope, the lowercase SHA-256 of protocol, API base without trailing slash and model joined by LF. Retries preserve both fields.",
        "turn/end.data.reason_type is 'success' | 'error' | 'interrupted'; when state=='completed', the turn MUST include a non-empty assistant/message.",
        "Minimal portable turn sequence accepted by both Windows myagent resume and Swift SessionIndex: turn/start -> user/message (surface_op='append') -> assistant/message (surface_op='append', source_event_seqs=[]) -> turn/end.",
        "When appending a new turn on iOS or Windows to an existing synced session file, preserve all prior event lines (lines 2..N) byte-for-byte so divergence detection (_extends) recognizes a clean fast-forward.",
    ],
}


def _row_to_fixture_dict(row: SyncRow) -> dict[str, Any]:
    return {
        "table": row.table,
        "pk": row.pk,
        "payload": dict(row.payload),
        "created_at": str(row.created_at),
        "updated_at": str(row.updated_at),
        "updated_by": str(row.updated_by),
        "deleted_at": str(row.deleted_at) if row.deleted_at is not None else None,
    }


def _build_sync_schema_v2(container: AppContainer) -> dict[str, Any]:
    registered_adapters = container.sync_store.registered_adapters
    registered_names = {adapter.table_name for adapter in registered_adapters}
    spec_names = set(_TABLE_SPECS.keys())
    if registered_names != spec_names:
        raise RuntimeError(
            f"Sync schema contract table set drifted! registered={sorted(registered_names)} "
            f"vs spec={sorted(spec_names)}"
        )

    adapter_order = {adapter.table_name: adapter.apply_order for adapter in registered_adapters}
    envelope_set = set(_SYNC_ENVELOPE_COLUMNS.keys())

    tables_out: dict[str, Any] = {}
    with container.db.read() as conn:
        all_sqlite_tables = sorted(
            str(r["name"])
            for r in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
            ).fetchall()
        )
        local_only_tables = [t for t in all_sqlite_tables if t not in registered_names]

        for table_name in sorted(registered_names):
            spec = _TABLE_SPECS[table_name]
            quoted = table_name.replace('"', '""')
            fk_rows = conn.execute(f'PRAGMA foreign_key_list("{quoted}")').fetchall()
            if fk_rows:
                raise RuntimeError(
                    f"Syncable table {table_name!r} still has SQLite FOREIGN KEY constraints"
                )
            col_rows = conn.execute(f'PRAGMA table_info("{quoted}")').fetchall()
            sqlite_cols = {
                str(r["name"]): {
                    "sqlite_type": str(r["type"]).upper(),
                    "nullable": not bool(r["notnull"]),
                    "pk": int(r["pk"]),
                }
                for r in col_rows
            }
            pk_col = str(spec["pk_column"])
            if pk_col not in sqlite_cols or sqlite_cols[pk_col]["pk"] != 1:
                raise RuntimeError(f"Table {table_name!r} PK column mismatch: expected {pk_col!r}")

            excluded = set(spec["local_only_excluded_columns"])
            expected_payload_cols = set(sqlite_cols.keys()) - {pk_col} - envelope_set - excluded
            declared_payload_cols = set(spec["columns"].keys())
            if expected_payload_cols != declared_payload_cols:
                raise RuntimeError(
                    f"Table {table_name!r} payload columns drifted! "
                    f"sqlite={sorted(expected_payload_cols)} vs spec={sorted(declared_payload_cols)}"
                )

            payload_columns: dict[str, Any] = {}
            for col_name in sorted(declared_payload_cols):
                col_meta = dict(spec["columns"][col_name])
                col_meta["sqlite_type"] = sqlite_cols[col_name]["sqlite_type"]
                col_meta["nullable"] = sqlite_cols[col_name]["nullable"]
                payload_columns[col_name] = col_meta

            entry: dict[str, Any] = {
                "apply_order": adapter_order[table_name],
                "pk_column": pk_col,
                "pk_format": spec["pk_format"],
                "merge_strategy": spec["merge_strategy"],
                "write_authority": spec["write_authority"],
                "blob_partition": spec["blob_partition"],
                "preset_seeding": spec["preset_seeding"],
                "local_only_excluded_columns": sorted(excluded),
                "payload_columns": payload_columns,
                "notes": list(spec["notes"]),
            }
            if "extra_rank_rule" in spec:
                entry["extra_rank_rule"] = spec["extra_rank_rule"]
            tables_out[table_name] = entry

    return {
        "schema_version": 2,
        "protocol_version": SYNC_PROTOCOL_VERSION,
        "table_count": len(tables_out),
        "registered_tables": sorted(registered_names),
        "seed_constants": {
            "seed_timestamp": str(SEED_TIMESTAMP),
            "seed_actor": str(SEED_ACTOR),
        },
        "sync_envelope_columns": _SYNC_ENVELOPE_COLUMNS,
        "local_only_tables": local_only_tables,
        "tables": tables_out,
        "chat_session_jsonl_v1": _CHAT_SESSION_JSONL_V1_CONTRACT,
    }


def _build_presets_v1(container: AppContainer) -> dict[str, Any]:
    # Trigger lazy deterministic preset seeding on the clean temp database.
    container.mood_service.list_words()
    container.mood_service.list_factors()
    container.values_service.get_universe()

    batch = container.sync_store.get_changes_since(0, InstanceId("ios#contract"))
    shared_tables = (
        "mood_words",
        "mood_factors",
        "core_values",
        "value_scenarios",
        "value_filaments",
    )
    presets_by_table: dict[str, list[dict[str, Any]]] = {}
    for tbl in shared_tables:
        rows = batch.tables.get(tbl, ())
        if not rows:
            raise RuntimeError(f"Expected seeded preset rows for table {tbl!r}, found none")
        items: list[dict[str, Any]] = []
        for row in sorted(rows, key=lambda r: r.pk):
            if str(row.created_at) != str(SEED_TIMESTAMP) or str(row.updated_by) != str(SEED_ACTOR):
                raise RuntimeError(
                    f"Shared preset {tbl}.{row.pk} must use SEED_TIMESTAMP/SEED_ACTOR"
                )
            items.append(
                {
                    "row": _row_to_fixture_dict(row),
                    "expected_canonical_json": row.canonical_json(),
                    "expected_canonical_hash": str(row.canonical_hash()),
                }
            )
        presets_by_table[tbl] = items

    return {
        "schema_version": 1,
        "seed_timestamp": str(SEED_TIMESTAMP),
        "seed_actor": str(SEED_ACTOR),
        "notes": [
            "Both Windows and iOS seed these 5 tables offline with identical SEED_TIMESTAMP and SEED_ACTOR.",
            "Because LWW timestamps and canonical hashes match byte-for-byte, independent cold starts converge with zero spurious conflicts.",
            "Windows-only starter tables listed under windows_only_starters MUST NOT be seeded on iOS.",
        ],
        "shared_deterministic_presets": presets_by_table,
        "windows_only_starters": {
            "custom_record_types": {
                "ios_must_not_seed": True,
                "starter_ids": ["quick-note"],
            },
            "activity_categories": {
                "ios_must_not_seed": True,
                "starter_ids": [
                    "cat-entertainment",
                    "cat-other",
                    "cat-study",
                    "cat-work",
                    "subcat-entertainment-other",
                    "subcat-other-other",
                    "subcat-study-other",
                    "subcat-work-other",
                ],
            },
        },
    }


def _build_ios_minimal_chat_jsonl() -> str:
    """Minimal portable JSONL v1 turn authored by iOS, valid for both Swift and Windows myagent."""
    lines = [
        {
            "type": "meta_data",
            "format_version": 1,
            "session_id": "86000000-0000-4000-8000-000000000000",
            "cwd": ".",
            "name": "默认会话",
            "created_at": "2026-12-20T09:00:00.000000Z",
            "updated_at": "2026-12-20T09:00:05.000000Z",
            "parent_session_id": None,
            "extra": {"lifeprism": {"version": 1, "session_id": "default"}},
        },
        {
            "type": "turn/start",
            "seq": 1,
            "turn": 1,
            "step": None,
            "surface_op": None,
            "data": {
                "extra": {
                    "lifeprism": {
                        "created_at": "2026-12-20T09:00:00.000000Z",
                        "run_id": "ios-run-1",
                        "retry_of": None,
                        "question": "帮我总结一下今天的想法",
                        "reference": None,
                    }
                }
            },
            "source_event_seqs": None,
            "timestamp": "2026-12-20T09:00:00.000000Z",
            "uuid": "86000000-0000-4000-8000-000000000001",
        },
        {
            "type": "user/message",
            "seq": 2,
            "turn": 1,
            "step": None,
            "surface_op": "append",
            "data": {"message": {"role": "user", "content": "帮我总结一下今天的想法"}},
            "source_event_seqs": None,
            "timestamp": "2026-12-20T09:00:00.000000Z",
            "uuid": "86000000-0000-4000-8000-000000000002",
        },
        {
            "type": "assistant/message",
            "seq": 3,
            "turn": 1,
            "step": None,
            "surface_op": "append",
            "data": {
                "message": {"role": "assistant", "content": "今天的核心关键词是专注与边界。"},
                "usage": {"prompt_tokens": 18, "completion_tokens": 11, "total_tokens": 29},
            },
            "source_event_seqs": [],
            "timestamp": "2026-12-20T09:00:04.000000Z",
            "uuid": "86000000-0000-4000-8000-000000000003",
        },
        {
            "type": "turn/end",
            "seq": 4,
            "turn": 1,
            "step": None,
            "surface_op": None,
            "data": {
                "reason_type": "success",
                "reason_text": "",
                "error_type": "",
                "extra": {
                    "lifeprism": {
                        "state": "completed",
                        "error": "",
                        "input_tokens": 18,
                        "output_tokens": 11,
                    }
                },
            },
            "source_event_seqs": None,
            "timestamp": "2026-12-20T09:00:05.000000Z",
            "uuid": "86000000-0000-4000-8000-000000000004",
        },
    ]
    return "".join(
        json.dumps(line, ensure_ascii=False, separators=(",", ":")) + "\n" for line in lines
    )


def _build_sync_tables_v2(container: AppContainer) -> dict[str, Any]:
    ts = UtcTimestamp("2026-12-20T08:00:00.000000Z")
    win = InstanceId("win#000000000001")
    ios = InstanceId("ios#000000000001")

    diary_body = "晨起散步\n保持清醒与自由。"
    conflict_body = "另一端离线草稿"
    conflict_hash = str(sha256_text(conflict_body))
    conflict_pk = deterministic_conflict_id(
        diary_date=LocalDate("2026-12-20"),
        content_hash=conflict_hash,
        source_device=str(ios),
        source_updated_at=ts,
    )
    ios_jsonl = _build_ios_minimal_chat_jsonl()
    ios_jsonl_bytes = ios_jsonl.encode("utf-8")
    ios_jsonl_sha = str(sha256_bytes(ios_jsonl_bytes))

    sample_type = RecordType(
        name="读书笔记",
        description="记录书目与评分",
        icon="BookOpen",
        color="#2B4C6F",
        source_kind="manual",
        archived=False,
        sort_order=1,
        fields=(
            RecordField("pages", "页数", "integer", "页", True, True),
            RecordField("rating", "评分", "float", "分", True, False),
            RecordField("author", "作者", "text", "", True, False),
        ),
    )
    sample_entry = Entry(
        type_id="type-reading",
        source_kind="manual",
        occurred_at="2026-12-20T07:30:00.000000Z",
        content_md="读完《架构整洁之道》第 22 章。",
        value_snapshot="创造",
        fields=(("pages", 42), ("rating", 5.0), ("author", "Robert C. Martin / Uncle Bob")),
    )

    sample_rows: list[SyncRow] = [
        SyncRow(
            table="diary",
            pk="2026-12-20",
            payload={
                "content_md": diary_body,
                "content_hash": str(sha256_text(diary_body)),
                "word_count": 12,
                "dot_actor": str(win),
                "dot_seq": 1,
                "version_json": '{"win#000000000001":1}',
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="diary_conflict_copies",
            pk=conflict_pk,
            payload={
                "diary_date": "2026-12-20",
                "content_md": conflict_body,
                "content_hash": conflict_hash,
                "source_device": str(ios),
                "source_updated_at": str(ts),
                "resolved_at": None,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="mood_entries",
            pk="01950000-0000-7000-8000-000000000001",
            payload={
                "score": 82,
                "mood_words_json": serialize_tags_json(["宁静", "专注/清醒"]),
                "factors_json": serialize_tags_json(["健康", "工作"]),
                "content": "节奏很稳\n继续保持",
                "occurred_at": str(ts),
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="mood_words",
            pk="01950000-0000-7000-8000-000000000002",
            payload={
                "name": "笃定",
                "icon": "Compass",
                "color": "#2b4c6f",
                "suggested_score": 80,
                "sort_order": 7,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="mood_factors",
            pk="01950000-0000-7000-8000-000000000003",
            payload={
                "name": "阅读",
                "sort_order": 18,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="core_values",
            pk="val-a1b2c3d4e5f6",
            payload={
                "roman": "VII",
                "keyword": "好奇",
                "english": "Curiosity",
                "essence": "保持对世界的发问。",
                "accent": "#2B4C6F",
                "halo_rgb": "43, 76, 111",
                "world_x": 0.25,
                "world_y": -0.5,
                "world_z": 1.0,
                "mobile_x": 0.0,
                "mobile_y": -0.25,
                "sort_order": 6,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="value_scenarios",
            pk="sc-a1b2c3d4e5f6",
            payload={
                "value_id": "val-a1b2c3d4e5f6",
                "kind": "situation",
                "context": "遇到陌生领域时",
                "commitment": "先做一个最小实验。",
                "practice": "记录三点观察。",
                "quadrant": 0,
                "sort_order": 0,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="value_filaments",
            pk="fil-a1b2c3d4e5f6",
            payload={
                "from_value_id": "val-a1b2c3d4e5f6",
                "to_value_id": "val-freedom",
                "tension": 0.75,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="commitments",
            pk="cmt-a1b2c3d4e5f6",
            payload={
                "content": "每天晚上十一点前放下手机。",
                "value_label": "健康",
                "status": "active",
                "status_note": "",
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="custom_record_types",
            pk="type-reading",
            payload=sample_type.payload(),
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="custom_records",
            pk="01950000-0000-7000-8000-000000000004",
            payload=sample_entry.payload(),
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="window_activity",
            pk="01950000-0000-7000-8000-000000000005",
            payload={
                "app": "Code.exe",
                "title": "LifePrism - Visual Studio Code",
                "started_at": "2026-12-20T07:00:00.000000Z",
                "ended_at": "2026-12-20T07:45:00.000000Z",
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="activity_categories",
            pk="cat-work",
            payload={
                "parent_id": None,
                "name": "工作",
                "color": "#5B8FF9",
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="activity_labels",
            pk="01950000-0000-7000-8000-000000000005",
            payload={
                "category_id": "cat-work",
                "subcategory_id": "subcat-work-other",
                "source": "model",
            },
            created_at=ts,
            updated_at=ts,
            updated_by=win,
        ),
        SyncRow(
            table="habit_facts",
            pk="day:01950000-0000-7000-8000-000000000009:2026-12-20",
            payload={"body": '{"done":1}'},
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="time_blocks",
            pk="01950000-0000-7000-8000-000000000007",
            payload={
                "content": "咖啡馆精读《ACT就是这么简单》",
                "started_at": "2026-12-20T01:15:00.000000Z",
                "ended_at": "2026-12-20T03:30:00.000000Z",
                "color": "#a5f3fc",
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="media_attachments",
            pk="01950000-0000-7000-8000-000000000006",
            payload={
                "owner_type": "custom_record",
                "owner_id": "01950000-0000-7000-8000-000000000004",
                "sha256": "b" * 64,
                "media_kind": "image",
                "ext": "jpg",
                "mime_type": "image/jpeg",
                "size_bytes": 4096,
                "sort_order": 0,
                "transcript_text": None,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="agent_documents",
            pk="AGENTS.md",
            payload={
                "content_md": "先给结论。",
                "version_json": json.dumps({ios: 1}, separators=(",", ":")),
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
        SyncRow(
            table="chat_session_files",
            pk="default",
            payload={
                "trace_id": "86000000-0000-4000-8000-000000000000",
                "sha256": ios_jsonl_sha,
                "size_bytes": len(ios_jsonl_bytes),
                "format_version": 1,
            },
            created_at=ts,
            updated_at=ts,
            updated_by=ios,
        ),
    ]

    adapters_by_name = {a.table_name: a for a in container.sync_store.registered_adapters}
    if {r.table for r in sample_rows} != set(adapters_by_name.keys()):
        raise RuntimeError("Golden sample rows must cover every single registered sync table")

    canonical_cases: list[dict[str, Any]] = []
    for row in sorted(sample_rows, key=lambda r: r.table):
        adapters_by_name[row.table].validate_row(row)
        canonical_cases.append(
            {
                "table": row.table,
                "row": _row_to_fixture_dict(row),
                "expected_canonical_json": row.canonical_json(),
                "expected_canonical_hash": str(row.canonical_hash()),
            }
        )

    # RFC 8785 nested JSON-in-TEXT edge case for custom_records.fields_json
    jcs_entry = Entry(
        type_id="type-reading",
        source_kind="manual",
        occurred_at="2026-12-20T07:35:00.000000Z",
        content_md="",
        value_snapshot="",
        fields=(("a_neg_zero", -0.0), ("b_int_float", 1.0), ("c_sci", 1e-7), ("d_slash", "a/b")),
    )
    jcs_row = SyncRow(
        table="custom_records",
        pk="01950000-0000-7000-8000-000000000099",
        payload=jcs_entry.payload(),
        created_at=ts,
        updated_at=ts,
        updated_by=ios,
    )
    adapters_by_name["custom_records"].validate_row(jcs_row)

    return {
        "schema_version": 2,
        "protocol_version": SYNC_PROTOCOL_VERSION,
        "all_tables_canonical_cases": canonical_cases,
        "nested_json_jcs_case": {
            "name": "custom_records_fields_json_rfc8785_floats_and_slash",
            "expected_fields_json": '{"a_neg_zero":0,"b_int_float":1,"c_sci":1e-7,"d_slash":"a/b"}',
            "row": _row_to_fixture_dict(jcs_row),
            "expected_canonical_json": jcs_row.canonical_json(),
            "expected_canonical_hash": str(jcs_row.canonical_hash()),
        },
        "windows_only_push_rejection_tables": [
            "activity_categories",
            "activity_labels",
            "window_activity",
        ],
        "expected_windows_only_error_code": "WINDOWS_ONLY_TABLE",
        "chat_session_ios_minimal_turn_v1": {
            "logical_session_id": "default",
            "trace_id": "86000000-0000-4000-8000-000000000000",
            "sha256": ios_jsonl_sha,
            "size_bytes": len(ios_jsonl_bytes),
            "jsonl": ios_jsonl,
            "expected_runs": [
                {
                    "run_id": "ios-run-1",
                    "retry_of": None,
                    "question": "帮我总结一下今天的想法",
                    "reference": None,
                    "answer": "今天的核心关键词是专注与边界。",
                    "state": "completed",
                    "input_tokens": 18,
                    "output_tokens": 11,
                }
            ],
        },
        "sample_record_type_fields_json_fields": [asdict(f) for f in sample_type.fields],
    }


def generate_all_sync_contracts() -> dict[str, str]:
    """Generate all 4 deterministic cross-platform sync contract files as UTF-8 LF JSON strings."""

    class _FixedClock:
        def now_utc(self) -> datetime:
            return datetime(2026, 12, 20, 8, 0, 0, tzinfo=UTC)

    with tempfile.TemporaryDirectory(prefix="lifeprism-sync-contracts-") as tmp_dir:
        base = Path(tmp_dir)
        settings_main = Settings.for_testing(base / "main", device_prefix="win-contract")
        settings_presets = Settings.for_testing(base / "presets", device_prefix="win-presets")
        with (
            AppContainer.build(
                settings_main, clock=_FixedClock(), enable_diary_mirror=False
            ) as main_container,
            AppContainer.build(
                settings_presets, clock=_FixedClock(), enable_diary_mirror=False
            ) as presets_container,
        ):
            sync_app = create_sync_app(main_container)
            sync_openapi_text = export_canonical_sync_openapi_json(sync_app)
            sync_schema_obj = _build_sync_schema_v2(main_container)
            presets_obj = _build_presets_v1(presets_container)
            tables_fixture_obj = _build_sync_tables_v2(main_container)

    def _dump(obj: object) -> str:
        return json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=True) + "\n"

    return {
        "sync-api.openapi.json": sync_openapi_text,
        "sync-schema.v2.json": _dump(sync_schema_obj),
        "fixtures/presets_v1.json": _dump(presets_obj),
        "fixtures/sync_tables_v2.json": _dump(tables_fixture_obj),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Export or verify deterministic LifePrism cross-platform Sync v2 contracts."
    )
    parser.add_argument(
        "--contracts-dir",
        type=Path,
        default=DEFAULT_CONTRACTS_DIR,
        help="Destination contracts directory (default: <repo>/contracts).",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        default=False,
        help="Verify tracked contract files match canonical output without modifying disk.",
    )
    args = parser.parse_args(argv)
    generated = generate_all_sync_contracts()

    if args.check:
        drifted: list[str] = []
        for rel_path, expected in generated.items():
            target = args.contracts_dir / rel_path
            if not target.exists():
                drifted.append(f"MISSING: {target}")
                continue
            existing = target.read_text(encoding="utf-8")
            if existing != expected:
                drifted.append(f"DRIFT: {target}")
        if drifted:
            sys.stderr.write(
                "Cross-platform sync contract drift detected:\n  "
                + "\n  ".join(drifted)
                + "\nRun `uv --directory backend run python ../scripts/export_sync_contracts.py`.\n"
            )
            return 1
        return 0

    for rel_path, content in generated.items():
        target = args.contracts_dir / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8", newline="\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
