-- Private research articles & trading journals (never exposed publicly).
CREATE TABLE IF NOT EXISTS research_articles (
    id              TEXT PRIMARY KEY,
    day             TEXT NOT NULL,
    instrument      TEXT NOT NULL,
    title           TEXT NOT NULL,
    category        TEXT NOT NULL,
    summary         TEXT NOT NULL,
    body            TEXT NOT NULL,
    key_points_json TEXT NOT NULL DEFAULT '[]',
    sources_json    TEXT NOT NULL DEFAULT '[]',
    prediction_json TEXT,
    trigger_kind    TEXT NOT NULL DEFAULT 'schedule',
    quote_price     TEXT NOT NULL DEFAULT '',
    created_at_ms   INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_research_articles_day
    ON research_articles(day DESC, created_at_ms DESC);

CREATE TABLE IF NOT EXISTS trading_journals (
    id              TEXT PRIMARY KEY,
    day             TEXT NOT NULL,
    instrument      TEXT NOT NULL,
    trigger_kind    TEXT NOT NULL,
    length_hint     TEXT NOT NULL DEFAULT 'medium',
    title           TEXT NOT NULL,
    mood            TEXT NOT NULL,
    topic_tag       TEXT NOT NULL,
    body            TEXT NOT NULL,
    facts_json      TEXT NOT NULL DEFAULT '[]',
    sources_json    TEXT NOT NULL DEFAULT '[]',
    prediction_json TEXT,
    quote_price     TEXT NOT NULL DEFAULT '',
    created_at_ms   INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_trading_journals_day
    ON trading_journals(day DESC, created_at_ms DESC);
