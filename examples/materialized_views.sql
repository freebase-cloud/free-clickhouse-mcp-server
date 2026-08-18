-- Get the free ClickHouse instance this script expects: https://freebase.cloud/free-clickhouse-cloud-instance
-- Materialized views, and the one thing everybody gets wrong about them.
--
-- A ClickHouse materialized view is an INSERT TRIGGER on the source table. It
-- sees each incoming block, runs the SELECT over that block only, and writes
-- the result to the target table. It does not re-read history and it does not
-- refresh on a schedule.
--
-- Consequence: creating a view over an existing table gives you an empty view.
-- The backfill at the bottom of this file is not optional.

-- ===========================================================================
-- 1. Daily rollup, aggregate state
-- ===========================================================================

-- The target table holds partial aggregate STATE, not final values. `sessions`
-- is a serialised HyperLogLog sketch — reading it as a plain column returns
-- binary garbage, which is exactly the bug people file against their own view.
CREATE TABLE IF NOT EXISTS daily_traffic
(
    event_date  Date,
    site        LowCardinality(String),
    channel     LowCardinality(String),
    events      UInt64,
    sessions    AggregateFunction(uniq, UUID),
    visitors    AggregateFunction(uniq, UInt64),
    revenue     UInt64
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(event_date)
ORDER BY (site, event_date, channel);

CREATE MATERIALIZED VIEW IF NOT EXISTS daily_traffic_mv TO daily_traffic AS
SELECT
    event_date,
    site,
    channel,
    count()               AS events,
    uniqState(session_id) AS sessions,
    uniqState(user_id)    AS visitors,
    sum(revenue_cents)    AS revenue
FROM events
GROUP BY event_date, site, channel;

-- Reading it. Every -State column needs its matching -Merge, and the outer
-- GROUP BY is required because AggregatingMergeTree merges asynchronously:
-- until a merge happens there may be several partial rows per key.
SELECT
    site,
    channel,
    sum(events)         AS events,
    uniqMerge(sessions) AS sessions,
    uniqMerge(visitors) AS visitors,
    sum(revenue) / 100  AS revenue
FROM daily_traffic
WHERE event_date >= today() - 30
GROUP BY site, channel
ORDER BY sessions DESC;


-- ===========================================================================
-- 2. A simpler view where SummingMergeTree is enough
--
-- If every measure is additive, you do not need aggregate state at all —
-- SummingMergeTree collapses rows with identical sort keys by adding the
-- numeric columns. Cheaper to write and far easier to query.
-- ===========================================================================
CREATE TABLE IF NOT EXISTS hourly_pageviews
(
    hour        DateTime,
    site        LowCardinality(String),
    device      LowCardinality(String),
    views       UInt64,
    total_ms    UInt64
)
ENGINE = SummingMergeTree
PARTITION BY toYYYYMM(hour)
ORDER BY (site, hour, device);

CREATE MATERIALIZED VIEW IF NOT EXISTS hourly_pageviews_mv TO hourly_pageviews AS
SELECT
    toStartOfHour(event_time) AS hour,
    site,
    device,
    count()          AS views,
    sum(duration_ms) AS total_ms
FROM events
WHERE event_type = 'page_view'
GROUP BY hour, site, device;

-- Still wrap reads in sum(). Rows are only collapsed when a merge runs, so a
-- naive SELECT can return several rows for the same hour.
SELECT
    hour,
    device,
    sum(views)                                     AS views,
    round(sum(total_ms) / nullIf(sum(views), 0))   AS avg_ms
FROM hourly_pageviews
WHERE site = 'shop' AND hour >= now() - INTERVAL 2 DAY
GROUP BY hour, device
ORDER BY hour, device;


-- ===========================================================================
-- 3. Backfill
--
-- Run this once, immediately after creating each view, or the rollup starts at
-- whatever moment you happened to run the CREATE. Insert into the TARGET table,
-- not into the view.
-- ===========================================================================
INSERT INTO daily_traffic
SELECT
    event_date, site, channel,
    count()               AS events,
    uniqState(session_id) AS sessions,
    uniqState(user_id)    AS visitors,
    sum(revenue_cents)    AS revenue
FROM events
WHERE event_date < today()          -- today is already flowing through the view
GROUP BY event_date, site, channel;

INSERT INTO hourly_pageviews
SELECT
    toStartOfHour(event_time) AS hour, site, device,
    count() AS views, sum(duration_ms) AS total_ms
FROM events
WHERE event_type = 'page_view' AND event_time < toStartOfHour(now())
GROUP BY hour, site, device;


-- ===========================================================================
-- 4. Verify the rollup agrees with the raw table
--
-- Do this after every backfill. A double-counted backfill is silent and the
-- numbers only look slightly wrong.
-- ===========================================================================
SELECT
    'raw' AS source, count() AS events, uniq(session_id) AS sessions
FROM events WHERE site = 'shop' AND event_date >= today() - 30
UNION ALL
SELECT
    'rollup' AS source, sum(events) AS events, uniqMerge(sessions) AS sessions
FROM daily_traffic WHERE site = 'shop' AND event_date >= today() - 30;


-- Housekeeping: dropping the view stops the trigger and leaves the data.
-- DROP VIEW IF EXISTS daily_traffic_mv;
-- DROP TABLE IF EXISTS daily_traffic;
