from __future__ import annotations

import uuid
from dataclasses import dataclass, replace

from lifeprism.contexts.values_commitments.domain import (
    DEFAULT_CORE_VALUES,
    DEFAULT_VALUE_FILAMENTS,
    Commitment,
    CommitmentRepository,
    CommitmentStatus,
    CoreValue,
    ScenarioKind,
    ValueFilament,
    ValueScenario,
    ValuesRepository,
    normalize_halo_rgb,
    normalize_hex_color,
)
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    NotFoundError,
    UnitOfWork,
    ValidationError,
    format_utc_us,
)

_VALUES_PRESETS_SEEDED_KEY = "values_presets_seeded_v1"

_ROMAN_NUMERALS: tuple[str, ...] = (
    "I",
    "II",
    "III",
    "IV",
    "V",
    "VI",
    "VII",
    "VIII",
    "IX",
    "X",
    "XI",
    "XII",
)


def _auto_roman(index: int) -> str:
    if 0 <= index < len(_ROMAN_NUMERALS):
        return _ROMAN_NUMERALS[index]
    return str(index + 1)


@dataclass(frozen=True, slots=True)
class CoreValueWithScenarios:
    value: CoreValue
    scenarios: list[ValueScenario]


@dataclass(frozen=True, slots=True)
class ValueUniverseSnapshot:
    values: list[CoreValueWithScenarios]
    filaments: list[ValueFilament]


class ValuesService:
    """Application service for Personal Values Field (core values, scenarios, filaments)."""

    def __init__(
        self,
        *,
        repo: ValuesRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id

    def _ensure_presets_seeded(self) -> None:
        if self._repo.get_meta(_VALUES_PRESETS_SEEDED_KEY) is not None:
            return
        with self._uow.transaction():
            if self._repo.get_meta(_VALUES_PRESETS_SEEDED_KEY) is not None:
                return
            if self._repo.count_all_values() == 0:
                now = format_utc_us(self._clock.now_utc())
                for idx, preset in enumerate(DEFAULT_CORE_VALUES):
                    self._repo.save_value(
                        CoreValue(
                            id=preset.id,
                            roman=preset.roman,
                            keyword=preset.keyword,
                            english=preset.english,
                            essence=preset.essence,
                            accent=preset.accent,
                            halo_rgb=preset.halo_rgb,
                            world_x=preset.world_x,
                            world_y=preset.world_y,
                            world_z=preset.world_z,
                            mobile_x=preset.mobile_x,
                            mobile_y=preset.mobile_y,
                            sort_order=idx,
                            created_at=now,
                            updated_at=now,
                            updated_by=self._instance_id,
                            deleted_at=None,
                            received_from_peer=None,
                            sync_seq=0,
                        )
                    )
                    for s_idx, sc in enumerate(preset.scenarios):
                        self._repo.save_scenario(
                            ValueScenario(
                                id=sc.id,
                                value_id=preset.id,
                                kind=sc.kind,
                                context=sc.context,
                                commitment=sc.commitment,
                                practice=sc.practice,
                                quadrant=sc.quadrant,
                                sort_order=s_idx,
                                created_at=now,
                                updated_at=now,
                                updated_by=self._instance_id,
                                deleted_at=None,
                                received_from_peer=None,
                                sync_seq=0,
                            )
                        )
                for fil in DEFAULT_VALUE_FILAMENTS:
                    self._repo.save_filament(
                        ValueFilament(
                            id=fil.id,
                            from_value_id=fil.from_value_id,
                            to_value_id=fil.to_value_id,
                            tension=fil.tension,
                            created_at=now,
                            updated_at=now,
                            updated_by=self._instance_id,
                            deleted_at=None,
                            received_from_peer=None,
                            sync_seq=0,
                        )
                    )
            self._repo.set_meta(_VALUES_PRESETS_SEEDED_KEY, "1")

    def get_universe(self) -> ValueUniverseSnapshot:
        self._ensure_presets_seeded()
        values = self._repo.list_values()
        scenarios = self._repo.list_scenarios()
        filaments = self._repo.list_filaments()

        by_value: dict[str, list[ValueScenario]] = {v.id: [] for v in values}
        for sc in scenarios:
            if sc.value_id in by_value:
                by_value[sc.value_id].append(sc)

        active_ids = set(by_value.keys())
        active_filaments = [
            f for f in filaments if f.from_value_id in active_ids and f.to_value_id in active_ids
        ]

        return ValueUniverseSnapshot(
            values=[CoreValueWithScenarios(value=v, scenarios=by_value[v.id]) for v in values],
            filaments=active_filaments,
        )

    def create_value(
        self,
        *,
        keyword: str,
        english: str = "",
        essence: str = "",
        roman: str | None = None,
        accent: str = "#2B4C6F",
        halo_rgb: str = "",
        world_x: float = 0.0,
        world_y: float = 0.0,
        world_z: float = 1.0,
        mobile_x: float = 0.0,
        mobile_y: float = 0.0,
    ) -> CoreValue:
        self._ensure_presets_seeded()
        kw = keyword.strip()
        if not kw:
            raise ValidationError("keyword cannot be empty", code="INVALID_KEYWORD")
        normalized_accent = normalize_hex_color(accent)
        normalized_halo = normalize_halo_rgb(halo_rgb, normalized_accent)

        with self._uow.transaction():
            existing = self._repo.list_values()
            next_order = max((v.sort_order for v in existing), default=-1) + 1
            resolved_roman = (roman.strip() if roman is not None else "") or _auto_roman(
                len(existing)
            )
            now = format_utc_us(self._clock.now_utc())
            item = CoreValue(
                id=f"val-{uuid.uuid4().hex[:12]}",
                roman=resolved_roman,
                keyword=kw,
                english=english.strip(),
                essence=essence.strip(),
                accent=normalized_accent,
                halo_rgb=normalized_halo,
                world_x=world_x,
                world_y=world_y,
                world_z=world_z,
                mobile_x=mobile_x,
                mobile_y=mobile_y,
                sort_order=next_order,
                created_at=now,
                updated_at=now,
                updated_by=self._instance_id,
                deleted_at=None,
                received_from_peer=None,
                sync_seq=0,
            )
            return self._repo.save_value(item)

    def update_value(
        self,
        value_id: str,
        *,
        keyword: str | None = None,
        english: str | None = None,
        essence: str | None = None,
        roman: str | None = None,
        accent: str | None = None,
        halo_rgb: str | None = None,
        world_x: float | None = None,
        world_y: float | None = None,
        world_z: float | None = None,
        mobile_x: float | None = None,
        mobile_y: float | None = None,
        sort_order: int | None = None,
    ) -> CoreValue:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            existing = self._repo.get_value(value_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"CoreValue not found: {value_id}")
            new_accent = normalize_hex_color(accent) if accent is not None else existing.accent
            if halo_rgb is not None:
                new_halo = normalize_halo_rgb(halo_rgb, new_accent)
            elif accent is not None:
                new_halo = normalize_halo_rgb("", new_accent)
            else:
                new_halo = existing.halo_rgb

            now = format_utc_us(self._clock.now_utc())
            updated = replace(
                existing,
                keyword=keyword.strip() if keyword is not None else existing.keyword,
                english=english.strip() if english is not None else existing.english,
                essence=essence.strip() if essence is not None else existing.essence,
                roman=roman.strip() if roman is not None else existing.roman,
                accent=new_accent,
                halo_rgb=new_halo,
                world_x=world_x if world_x is not None else existing.world_x,
                world_y=world_y if world_y is not None else existing.world_y,
                world_z=world_z if world_z is not None else existing.world_z,
                mobile_x=mobile_x if mobile_x is not None else existing.mobile_x,
                mobile_y=mobile_y if mobile_y is not None else existing.mobile_y,
                sort_order=sort_order if sort_order is not None else existing.sort_order,
                updated_at=now,
                updated_by=self._instance_id,
                received_from_peer=None,
            )
            return self._repo.save_value(updated)

    def delete_value(self, value_id: str) -> None:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            existing = self._repo.get_value(value_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"CoreValue not found: {value_id}")
            now = format_utc_us(self._clock.now_utc())
            self._repo.save_value(
                replace(
                    existing,
                    deleted_at=now,
                    updated_at=now,
                    updated_by=self._instance_id,
                    received_from_peer=None,
                )
            )
            for sc in self._repo.list_scenarios(value_id=value_id):
                self._repo.save_scenario(
                    replace(
                        sc,
                        deleted_at=now,
                        updated_at=now,
                        updated_by=self._instance_id,
                        received_from_peer=None,
                    )
                )
            for fil in self._repo.list_filaments():
                if fil.from_value_id == value_id or fil.to_value_id == value_id:
                    self._repo.save_filament(
                        replace(
                            fil,
                            deleted_at=now,
                            updated_at=now,
                            updated_by=self._instance_id,
                            received_from_peer=None,
                        )
                    )

    def create_scenario(
        self,
        *,
        value_id: str,
        kind: ScenarioKind,
        context: str,
        commitment: str,
        practice: str = "",
        quadrant: int | None = None,
    ) -> ValueScenario:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            parent = self._repo.get_value(value_id)
            if parent is None or parent.deleted_at is not None:
                raise NotFoundError(f"CoreValue not found: {value_id}")
            siblings = self._repo.list_scenarios(value_id=value_id)
            next_order = max((s.sort_order for s in siblings), default=-1) + 1
            resolved_quadrant = quadrant if quadrant is not None else (len(siblings) % 4)
            now = format_utc_us(self._clock.now_utc())
            item = ValueScenario(
                id=f"sc-{uuid.uuid4().hex[:12]}",
                value_id=value_id,
                kind=kind,
                context=context.strip(),
                commitment=commitment.strip(),
                practice=practice.strip(),
                quadrant=resolved_quadrant,
                sort_order=next_order,
                created_at=now,
                updated_at=now,
                updated_by=self._instance_id,
                deleted_at=None,
                received_from_peer=None,
                sync_seq=0,
            )
            return self._repo.save_scenario(item)

    def update_scenario(
        self,
        scenario_id: str,
        *,
        kind: ScenarioKind | None = None,
        context: str | None = None,
        commitment: str | None = None,
        practice: str | None = None,
        quadrant: int | None = None,
        sort_order: int | None = None,
    ) -> ValueScenario:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            existing = self._repo.get_scenario(scenario_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"ValueScenario not found: {scenario_id}")
            now = format_utc_us(self._clock.now_utc())
            updated = replace(
                existing,
                kind=kind if kind is not None else existing.kind,
                context=context.strip() if context is not None else existing.context,
                commitment=commitment.strip() if commitment is not None else existing.commitment,
                practice=practice.strip() if practice is not None else existing.practice,
                quadrant=quadrant if quadrant is not None else existing.quadrant,
                sort_order=sort_order if sort_order is not None else existing.sort_order,
                updated_at=now,
                updated_by=self._instance_id,
                received_from_peer=None,
            )
            return self._repo.save_scenario(updated)

    def delete_scenario(self, scenario_id: str) -> None:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            existing = self._repo.get_scenario(scenario_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"ValueScenario not found: {scenario_id}")
            now = format_utc_us(self._clock.now_utc())
            self._repo.save_scenario(
                replace(
                    existing,
                    deleted_at=now,
                    updated_at=now,
                    updated_by=self._instance_id,
                    received_from_peer=None,
                )
            )

    def create_filament(
        self,
        *,
        from_value_id: str,
        to_value_id: str,
        tension: float = 0.75,
    ) -> ValueFilament:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            v1 = self._repo.get_value(from_value_id)
            v2 = self._repo.get_value(to_value_id)
            if v1 is None or v1.deleted_at is not None:
                raise NotFoundError(f"CoreValue not found: {from_value_id}")
            if v2 is None or v2.deleted_at is not None:
                raise NotFoundError(f"CoreValue not found: {to_value_id}")
            for existing in self._repo.list_filaments():
                pair = {existing.from_value_id, existing.to_value_id}
                if pair == {from_value_id, to_value_id}:
                    raise ValidationError(
                        "Filament between these two values already exists",
                        code="DUPLICATE_FILAMENT",
                    )
            now = format_utc_us(self._clock.now_utc())
            item = ValueFilament(
                id=f"fil-{uuid.uuid4().hex[:12]}",
                from_value_id=from_value_id,
                to_value_id=to_value_id,
                tension=tension,
                created_at=now,
                updated_at=now,
                updated_by=self._instance_id,
                deleted_at=None,
                received_from_peer=None,
                sync_seq=0,
            )
            return self._repo.save_filament(item)

    def delete_filament(self, filament_id: str) -> None:
        self._ensure_presets_seeded()
        with self._uow.transaction():
            existing = self._repo.get_filament(filament_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"ValueFilament not found: {filament_id}")
            now = format_utc_us(self._clock.now_utc())
            self._repo.save_filament(
                replace(
                    existing,
                    deleted_at=now,
                    updated_at=now,
                    updated_by=self._instance_id,
                    received_from_peer=None,
                )
            )


class CommitmentService:
    """Application service for standalone Commitments list."""

    def __init__(
        self,
        *,
        repo: CommitmentRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        instance_id: InstanceId,
    ) -> None:
        self._repo = repo
        self._uow = uow
        self._clock = clock
        self._instance_id = instance_id

    def list_commitments(
        self,
        *,
        status: CommitmentStatus | None = None,
    ) -> list[Commitment]:
        return self._repo.list_commitments(status=status)

    def create_commitment(
        self,
        *,
        content: str,
        value_label: str = "",
    ) -> Commitment:
        with self._uow.transaction():
            now = format_utc_us(self._clock.now_utc())
            item = Commitment(
                id=f"cmt-{uuid.uuid4().hex[:12]}",
                content=content.strip(),
                value_label=value_label.strip(),
                status="active",
                status_note="",
                created_at=now,
                updated_at=now,
                updated_by=self._instance_id,
                deleted_at=None,
                received_from_peer=None,
                sync_seq=0,
            )
            return self._repo.save_commitment(item)

    def update_commitment(
        self,
        commitment_id: str,
        *,
        content: str | None = None,
        value_label: str | None = None,
        status: CommitmentStatus | None = None,
        status_note: str | None = None,
    ) -> Commitment:
        with self._uow.transaction():
            existing = self._repo.get_commitment(commitment_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Commitment not found: {commitment_id}")
            now = format_utc_us(self._clock.now_utc())
            updated = replace(
                existing,
                content=content.strip() if content is not None else existing.content,
                value_label=(
                    value_label.strip() if value_label is not None else existing.value_label
                ),
                status=status if status is not None else existing.status,
                status_note=(
                    status_note.strip() if status_note is not None else existing.status_note
                ),
                updated_at=now,
                updated_by=self._instance_id,
                received_from_peer=None,
            )
            return self._repo.save_commitment(updated)

    def delete_commitment(self, commitment_id: str) -> None:
        with self._uow.transaction():
            existing = self._repo.get_commitment(commitment_id)
            if existing is None or existing.deleted_at is not None:
                raise NotFoundError(f"Commitment not found: {commitment_id}")
            now = format_utc_us(self._clock.now_utc())
            self._repo.save_commitment(
                replace(
                    existing,
                    deleted_at=now,
                    updated_at=now,
                    updated_by=self._instance_id,
                    received_from_peer=None,
                )
            )
