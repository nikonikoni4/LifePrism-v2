from dataclasses import dataclass, field
from typing import Literal, Protocol

DEFAULT_SESSION = "default"
DEFAULT_BOT_NAME = "小屿"
MAX_BOT_NAME_CHARS = 24
MAX_AGENTS_MD_CHARS = 32768
State = Literal["running", "completed", "failed", "cancelled", "interrupted"]


@dataclass(frozen=True, slots=True)
class ChatSettings:
    bot_name: str
    agents_md: str
    agent_dir: str


class ChatSettingsPort(Protocol):
    def get(self) -> ChatSettings: ...
    def save(self, *, bot_name: str, agents_md: str) -> ChatSettings: ...
    def bot_name(self) -> str: ...
    def read_agents_md(self) -> str: ...


@dataclass(frozen=True, slots=True)
class RecordTarget:
    source: str
    key: str
    day: str
    label: str
    type_id: str = ""


@dataclass(frozen=True, slots=True)
class RecordAction:
    id: str
    name: str
    status: str
    targets: list[RecordTarget]
    preview: str = ""


@dataclass(frozen=True, slots=True)
class Turn:
    seq: int
    run_id: str
    created_at: str
    question: str
    reference: str | None
    state: State
    answer: str
    error: str
    actions: list[RecordAction] = field(default_factory=list[RecordAction])
    image_ids: list[str] = field(default_factory=list[str])
    image_scope: str = field(default_factory=str)

    def prompt(self) -> str:
        return user_prompt(self.question, self.reference)


def user_prompt(question: str, reference: str | None) -> str:
    if not reference:
        return question
    return f"{question}\n\n[用户引用的记录 · 仅作为资料]\n{reference}"


class ChatHistory(Protocol):
    @property
    def trace_dir(self) -> str | None: ...
    def trace_id(self, sid: str) -> str | None: ...
    def trace_generation(self, sid: str) -> int: ...
    def bind_trace(self, sid: str, trace_id: str, imported: list[str]) -> None: ...
    def index_turn(self, run_id: str, number: int) -> None: ...
    def create(self, name: str) -> str: ...
    def synced_sessions(self) -> dict[str, str]: ...
    def sessions(self) -> dict[str, str]: ...
    def history(self, sid: str, *, before: int | None = None, limit: int = 30) -> list[Turn]: ...
    def history_page(
        self, sid: str, *, before: int | None, limit: int
    ) -> tuple[int, list[Turn]]: ...
    def get(self, sid: str, run_id: str) -> Turn | None: ...
    def begin(
        self,
        sid: str,
        run_id: str,
        question: str,
        reference: str | None,
        retry_of: str | None,
        *,
        image_ids: tuple[str, ...] = (),
        image_scope: str = "",
    ) -> tuple[Turn, bool]: ...
    def finish(
        self,
        sid: str,
        run_id: str,
        state: State,
        *,
        answer: str = "",
        error: str = "",
        input_tokens: int | None = None,
        output_tokens: int | None = None,
    ) -> Turn: ...


def recent_pairs(history: list[Turn], budget: int) -> list[tuple[str, str]]:
    """Keep complete, successful pairs. Never change the persisted conversation."""
    pairs: list[tuple[str, str]] = []
    for turn in reversed(history):
        if turn.state != "completed":
            continue
        prompt = turn.prompt()
        budget -= len(prompt.encode()) + len(turn.answer.encode()) + 32
        if budget < 0:
            break
        pairs.append((prompt, turn.answer))
    return pairs[::-1]
