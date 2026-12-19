"""Allowlisted model transport facts, without prompts, URLs, credentials or exceptions."""

from contextvars import ContextVar
from dataclasses import dataclass, field


@dataclass
class ModelMetrics:
    provider: str | None = None
    model: str | None = None
    temperature: float | None = None
    max_tokens: int | None = None
    input_tokens: int | None = None
    output_tokens: int | None = None
    status: int | None = None
    attempts: int = 0
    errors: list[str] = field(default_factory=list[str])
    truncated: bool = False
    error: str | None = None


# Bound only within one worker thread for one call. Probe/chat calls have no observer.
model_metrics: ContextVar[ModelMetrics | None] = ContextVar("model_metrics", default=None)
