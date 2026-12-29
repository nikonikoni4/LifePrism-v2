-- One LWW register per independent profile, dated plan, civil day, chain or zone.
CREATE TABLE habit_facts (
    id TEXT PRIMARY KEY NOT NULL,
    body TEXT NOT NULL,
    created_at TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_by TEXT NOT NULL,
    deleted_at TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
    received_from_peer TEXT DEFAULT NULL,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
CREATE INDEX habit_fact_changes ON habit_facts(sync_seq);

-- v22 recorded revisions for profiles and chains but only a snapshot for plans/days.
-- Use their owner's last committed time. Allocate unique local sequences atomically.
WITH legacy(id,body,rev,removed) AS (
  SELECT 'profile:'||id,profile,revision,0 FROM habits
  UNION ALL SELECT 'profile:'||habit_id,'{}',revision,1 FROM habit_retirements
  UNION ALL SELECT 'plan:'||p.habit_id||':'||p.effective_day,
    json_object('level',p.level,'days',json(p.weekdays),'frequency',p.frequency,'reason',p.reason),
    h.revision,0 FROM habit_plans p JOIN habits h ON h.id=p.habit_id
  UNION ALL SELECT 'day:'||d.habit_id||':'||d.day,
    json_object('done',d.done),h.revision,0 FROM habit_days d JOIN habits h ON h.id=d.habit_id
  UNION ALL SELECT 'chain:'||id,
    json_object('name',name,'anchor',anchor,'reminder',reminder,'steps',json(steps)),
    revision,0 FROM habit_chains
  UNION ALL SELECT 'zone',json_object('zone',zone),revision,0 FROM habit_receipts
    WHERE revision=(SELECT MIN(revision) FROM habit_receipts)
)
INSERT INTO habit_facts(id,body,created_at,updated_at,updated_by,deleted_at,sync_seq)
SELECT l.id,l.body,r.committed_at,r.committed_at,
    (SELECT value FROM local_meta WHERE key='instance_id'),
    CASE WHEN l.removed=1 THEN r.committed_at END,
    MAX(CAST((SELECT value FROM local_meta WHERE key='current_sync_seq') AS INTEGER),
        (SELECT MAX(revision) FROM habit_receipts)) + ROW_NUMBER() OVER (ORDER BY l.id)
FROM legacy l LEFT JOIN habit_receipts r ON r.revision=l.rev;

UPDATE local_meta SET value=CAST((SELECT MAX(sync_seq) FROM habit_facts) AS TEXT)
WHERE key='current_sync_seq' AND EXISTS(SELECT 1 FROM habit_facts);

DROP TABLE habit_chains;
DROP TABLE habit_days;
DROP TABLE habit_plans;
DROP TABLE habit_retirements;
DROP TABLE habits;
