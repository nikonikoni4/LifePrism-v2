-- Windows-local until both platforms can negotiate the same habit schema.
CREATE TABLE habit_receipts (
    revision INTEGER PRIMARY KEY,
    request_id TEXT NOT NULL UNIQUE,
    digest TEXT NOT NULL,
    zone TEXT NOT NULL,
    committed_at TEXT NOT NULL CHECK (committed_at GLOB '????-??-??T??:??:??.??????Z')
);
CREATE TABLE habits (
    id TEXT PRIMARY KEY NOT NULL,
    profile TEXT NOT NULL,
    revision INTEGER NOT NULL
);
CREATE TABLE habit_plans (
    habit_id TEXT NOT NULL,
    effective_day TEXT NOT NULL,
    level INTEGER NOT NULL CHECK (level BETWEEN 0 AND 4),
    weekdays TEXT NOT NULL,
    frequency TEXT NOT NULL,
    reason TEXT NOT NULL,
    PRIMARY KEY(habit_id,effective_day)
);
CREATE TABLE habit_days (
    habit_id TEXT NOT NULL,
    day TEXT NOT NULL,
    done INTEGER NOT NULL CHECK (done IN (0,1)),
    PRIMARY KEY(habit_id,day)
);
CREATE INDEX habit_days_by_date ON habit_days(day,habit_id);
CREATE TABLE habit_retirements (
    habit_id TEXT PRIMARY KEY NOT NULL,
    revision INTEGER NOT NULL
);
CREATE TABLE habit_chains (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    anchor TEXT NOT NULL,
    reminder TEXT NOT NULL,
    steps TEXT NOT NULL,
    revision INTEGER NOT NULL
);
