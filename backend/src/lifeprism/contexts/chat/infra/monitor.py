from typing import LiteralString

from lifeprism.contexts.chat.application import DEFAULT_SESSION
from lifeprism.contexts.chat.application.monitor import (
    MonitoredCall,
    MonitoredRun,
    MonitorPage,
    RunTotals,
    ToolOutcome,
    ToolTotals,
)
from lifeprism.infra.db import Database
from lifeprism.shared.time import format_utc_us, parse_utc_us

# Filter runs without duplicating their token counts for each tool. Never select chat content.
_SCOPE = """
WITH scope AS (
    SELECT d.run_id, d.started_at, d.model, d.duration_ms, d.failure, d.requests, d.reported,
           r.rowid AS execution_order, r.state, r.turn_seq, r.input_tokens, r.output_tokens,
           s.trace_id, r.trace_turn
    FROM chat_diagnostics d JOIN chat_runs r ON r.id=d.run_id
    JOIN chat_turns t ON t.seq=r.turn_seq
    JOIN chat_sessions s ON s.id=t.session_id
    WHERE t.session_id=:session AND d.started_at>=:start AND d.started_at<:end
), matched AS (
    SELECT * FROM scope WHERE (:model IS NULL OR model=:model)
    AND (:tool IS NULL OR EXISTS (
        SELECT 1 FROM chat_tool_calls c WHERE c.run_id=scope.run_id AND c.name=:tool
    ))
)
"""

_CALLS = """
, calls AS (
    SELECT c.run_id, c.ordinal, c.name, c.duration_ms, c.failure,
           COALESCE(c.outcome, CASE WHEN m.state='running' THEN 'running'
                WHEN m.state='cancelled' THEN 'cancelled' ELSE 'interrupted' END) AS outcome
    FROM chat_tool_calls c JOIN matched m ON m.run_id=c.run_id
)
"""

_PAGE = """
, page AS (
    SELECT * FROM matched ORDER BY started_at DESC, execution_order DESC LIMIT :limit OFFSET :offset
)
"""


def _query(statement: LiteralString, *, page: bool = False, calls: bool = False) -> str:
    """Only fixed SQL fragments belong here. All filter values are bound separately."""
    return _SCOPE + (_PAGE if page else "") + (_CALLS if calls else "") + statement


class SqliteChatMonitor:
    def __init__(self, db: Database):
        self.db = db

    def start(self, run_id: str, model: str) -> None:
        with self.db.transaction() as conn:
            conn.execute(
                "INSERT INTO chat_diagnostics(run_id,started_at,model) VALUES (?,?,?)",
                (run_id, format_utc_us(self.db.clock.now_utc()), model),
            )

    def called(self, run_id: str, ordinal: int, name: str) -> None:
        with self.db.transaction() as conn:
            conn.execute(
                "INSERT INTO chat_tool_calls(run_id,ordinal,name) VALUES(?,?,?)",
                (run_id, ordinal, name),
            )

    def result(
        self,
        run_id: str,
        ordinal: int,
        outcome: ToolOutcome,
        duration_ms: int | None,
        failure: str | None,
    ) -> None:
        with self.db.transaction() as conn:
            conn.execute(
                """UPDATE chat_tool_calls SET outcome=?,duration_ms=?,failure=?
                   WHERE run_id=? AND ordinal=?""",
                (outcome, duration_ms, failure, run_id, ordinal),
            )

    def finish(
        self, run_id: str, duration_ms: int, failure: str | None, requests: int, reported: int
    ) -> None:
        with self.db.transaction() as conn:
            conn.execute(
                """UPDATE chat_diagnostics SET duration_ms=?,failure=?,requests=?,reported=?
                   WHERE run_id=? AND duration_ms IS NULL""",
                (duration_ms, failure, requests, reported, run_id),
            )

    def page(
        self, start: str, end: str, model: str | None, tool: str | None, offset: int, limit: int
    ) -> MonitorPage:
        args = dict(
            session=DEFAULT_SESSION,
            start=start,
            end=end,
            model=model,
            tool=tool,
            offset=offset,
            limit=limit,
        )
        with self.db.read() as conn:
            models = [
                r[0]
                for r in conn.execute(
                    _query("SELECT DISTINCT model FROM scope ORDER BY model"), args
                )
            ]
            tools = [
                r[0]
                for r in conn.execute(
                    _query(
                        "SELECT DISTINCT name FROM chat_tool_calls JOIN scope USING(run_id) ORDER BY name"
                    ),
                    args,
                )
            ]
            totals = RunTotals(
                *conn.execute(
                    _query("""
                SELECT count(*), count(*) FILTER (WHERE state='completed'),
                       count(*) FILTER (WHERE state='failed'), count(*) FILTER (WHERE state='cancelled'),
                       count(*) FILTER (WHERE state='interrupted'), count(*) FILTER (WHERE state='running'),
                       avg(duration_ms), sum(input_tokens), sum(output_tokens),
                       coalesce(sum(requests),0), coalesce(sum(reported),0)
                FROM matched"""),
                    args,
                ).fetchone()
            )
            by_tool = [
                ToolTotals(*r)
                for r in conn.execute(
                    _query(
                        """
                SELECT name, sum(outcome='success'), sum(outcome='failed'), sum(outcome='denied'),
                       sum(outcome='interrupted'), sum(outcome='cancelled'), sum(outcome='running'),
                       avg(duration_ms) FROM calls WHERE :tool IS NULL OR name=:tool
                GROUP BY name ORDER BY count(*) DESC, name""",
                        calls=True,
                    ),
                    args,
                )
            ]
            # Preserve all sibling calls for a matched run, even under a tool filter.
            calls: dict[str, list[MonitoredCall]] = {}
            for row in conn.execute(
                _query(
                    """
                SELECT c.run_id,c.name,c.outcome,c.duration_ms,c.failure
                FROM calls c JOIN page USING(run_id) ORDER BY c.run_id,c.ordinal""",
                    page=True,
                    calls=True,
                ),
                args,
            ):
                calls.setdefault(row[0], []).append(MonitoredCall(*row[1:]))
            runs = [
                MonitoredRun(
                    number=r["turn_seq"],
                    attempt=r["attempt"],
                    started_at=parse_utc_us(r["started_at"]),
                    model=r["model"],
                    state=r["state"],
                    duration_ms=r["duration_ms"],
                    failure=r["failure"],
                    input_tokens=r["input_tokens"],
                    output_tokens=r["output_tokens"],
                    requests=r["requests"],
                    reported=r["reported"],
                    calls=calls.get(r["run_id"], []),
                    trace_id=r["trace_id"] if r["trace_turn"] else None,
                    trace_turn=r["trace_turn"],
                )
                for r in conn.execute(
                    _query(
                        """
                SELECT p.*,
                       (SELECT count(*) FROM chat_runs a WHERE a.turn_seq=p.turn_seq AND
                        a.rowid <= p.execution_order) AS attempt
                FROM page p ORDER BY p.started_at DESC, p.execution_order DESC""",
                        page=True,
                    ),
                    args,
                )
            ]
        return MonitorPage(models, tools, totals, by_tool, runs)
