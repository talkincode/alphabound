-- Legacy history belongs to cycle 1. Only a confirmed boundary creates a row;
-- installing the schema (including on an already-flat book) is not a reset.
CREATE TABLE strategy_cycles (
    id INTEGER PRIMARY KEY CHECK(id >= 2),
    previous_id INTEGER NOT NULL UNIQUE CHECK(id = previous_id + 1),
    confirmed_ts TEXT NOT NULL UNIQUE,
    old_hwm TEXT NOT NULL, new_hwm TEXT NOT NULL, old_drawdown TEXT NOT NULL,
    confirmed_via TEXT NOT NULL CHECK(confirmed_via = 'dashboard_session'),
    confirmation TEXT NOT NULL CHECK(confirmation = '确认')
);
CREATE TRIGGER strategy_cycles_append_only BEFORE INSERT ON strategy_cycles
WHEN NEW.previous_id != COALESCE((SELECT MAX(id) FROM strategy_cycles),1)
BEGIN SELECT RAISE(ABORT,'stale or replaced cycle boundary'); END;
CREATE TRIGGER strategy_cycles_immutable_update BEFORE UPDATE ON strategy_cycles
BEGIN SELECT RAISE(ABORT,'immutable cycle boundary'); END;
CREATE TRIGGER strategy_cycles_immutable_delete BEFORE DELETE ON strategy_cycles
BEGIN SELECT RAISE(ABORT,'immutable cycle boundary'); END;
ALTER TABLE equity_samples ADD COLUMN strategy_cycle_id INTEGER NOT NULL DEFAULT 1;
ALTER TABLE equity_samples ADD COLUMN cycle_hwm TEXT;
ALTER TABLE equity_samples ADD COLUMN cycle_drawdown TEXT;
CREATE INDEX idx_equity_strategy_cycle ON equity_samples(strategy_cycle_id,ts);
-- Both sides of a boundary use the identical net asset value. An entire
-- cycle shorter than the minute sampler is still represented in reports.
CREATE VIEW strategy_cycle_marks AS
SELECT strategy_cycle_id AS cycle_id,ts,equity,COALESCE(cycle_drawdown,drawdown) AS dd,COALESCE(cycle_hwm,hwm) AS hwm,1 AS mark_order FROM equity_samples WHERE interval='1m'
UNION ALL SELECT previous_id,confirmed_ts,new_hwm,old_drawdown,old_hwm,2 FROM strategy_cycles
UNION ALL SELECT id,confirmed_ts,new_hwm,'0',new_hwm,0 FROM strategy_cycles;
