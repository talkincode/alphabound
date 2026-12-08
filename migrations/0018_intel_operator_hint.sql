-- Extend alphabound.intel.v1 storage to accept kind = 'operator_hint'.
-- SQLite cannot alter a CHECK constraint in place, so rebuild the table
-- while preserving all existing rows and indexes.

CREATE TABLE intel_v2 (
    id            TEXT PRIMARY KEY,
    source_id     TEXT NOT NULL,
    kind          TEXT NOT NULL CHECK (kind IN ('macro','news','flow','regulatory','narrative','onchain','operator_hint')),
    instrument    TEXT NOT NULL,
    headline      TEXT NOT NULL,
    body          TEXT NOT NULL,
    claims_json   TEXT NOT NULL,
    tags_json     TEXT NOT NULL DEFAULT '[]',
    refs_json     TEXT NOT NULL DEFAULT '[]',
    conf_milles   INTEGER NOT NULL,
    as_of_ms      INTEGER NOT NULL,
    expires_ms    INTEGER NOT NULL,
    dedup_key     TEXT NOT NULL UNIQUE,
    nonce         TEXT NOT NULL,
    signature     TEXT NOT NULL,
    accepted_ms   INTEGER NOT NULL
);

INSERT INTO intel_v2 (
    id, source_id, kind, instrument, headline, body,
    claims_json, tags_json, refs_json, conf_milles,
    as_of_ms, expires_ms, dedup_key, nonce, signature, accepted_ms
)
SELECT
    id, source_id, kind, instrument, headline, body,
    claims_json, tags_json, refs_json, conf_milles,
    as_of_ms, expires_ms, dedup_key, nonce, signature, accepted_ms
FROM intel;

DROP TABLE intel;
ALTER TABLE intel_v2 RENAME TO intel;

CREATE INDEX IF NOT EXISTS idx_intel_accepted ON intel(accepted_ms DESC);
CREATE INDEX IF NOT EXISTS idx_intel_expires ON intel(expires_ms);
CREATE INDEX IF NOT EXISTS idx_intel_kind ON intel(kind, accepted_ms DESC);
