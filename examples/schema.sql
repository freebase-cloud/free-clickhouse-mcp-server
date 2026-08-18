-- Part of the freebase.cloud examples — https://freebase.cloud
-- Web analytics event stream — ClickHouse 24.1 SQL
--
-- Run these statements in order through the `events_query` MCP tool or the HTTP
-- interface. Nothing here depends on a specific database name; adjust if your
-- connection points somewhere other than the default.

-- ---------------------------------------------------------------------------
-- Raw event stream. One row per interaction.
--
-- ORDER BY is the primary index, not a sort preference: rows are physically
-- stored in this order and a sparse index is built over it. `site` comes first
-- because every query in analytics.sql filters on it; `event_date` second
-- because every query has a date range. Reversing those two would make every
-- single-site query scan every site.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS events
(
    event_time    DateTime,
    event_date    Date DEFAULT toDate(event_time),
    site          LowCardinality(String),
    event_type    LowCardinality(String),      -- page_view | click | signup | purchase
    user_id       UInt64,
    session_id    UUID,
    path          String,
    referrer      String,
    channel       LowCardinality(String),      -- organic | paid | social | direct | email
    country       LowCardinality(String),
    device        LowCardinality(String),      -- desktop | mobile | tablet
    duration_ms   UInt32,
    revenue_cents UInt32 DEFAULT 0
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(event_date)
ORDER BY (site, event_date, event_type, user_id)
TTL event_date + INTERVAL 18 MONTH        -- parts are dropped once fully expired
SETTINGS index_granularity = 8192;

-- A skip index for the one high-cardinality column that gets filtered but is
-- not in the sort key. Bloom filters on paths are cheap and cut granules on a
-- `path = '/checkout'` style predicate.
ALTER TABLE events
    ADD INDEX IF NOT EXISTS idx_path path TYPE bloom_filter(0.01) GRANULARITY 4;


-- ---------------------------------------------------------------------------
-- One row per session, deduplicated. ReplacingMergeTree keeps the row with the
-- highest `updated_at` per sort key — eventually. Merges are asynchronous, so a
-- query that must see the deduplicated state either uses FINAL (slow) or does
-- the deduplication itself with argMax (fast). analytics.sql shows both.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sessions
(
    session_id   UUID,
    site         LowCardinality(String),
    user_id      UInt64,
    started_at   DateTime,
    ended_at     DateTime,
    page_count   UInt16,
    channel      LowCardinality(String),
    country      LowCardinality(String),
    device       LowCardinality(String),
    converted    UInt8,
    updated_at   DateTime DEFAULT now()
)
ENGINE = ReplacingMergeTree(updated_at)
PARTITION BY toYYYYMM(started_at)
ORDER BY (site, session_id);


-- ---------------------------------------------------------------------------
-- A small dimension table, kept as a plain lookup. Joined rarely; when it is
-- joined it goes on the right of the JOIN because ClickHouse loads the right
-- side into memory.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS campaigns
(
    campaign_id  String,
    channel      LowCardinality(String),
    name         String,
    started_on   Date,
    budget_cents UInt64
)
ENGINE = MergeTree
ORDER BY campaign_id;


-- ---------------------------------------------------------------------------
-- Sanity checks
-- ---------------------------------------------------------------------------
SELECT version();

SHOW CREATE TABLE events FORMAT TSVRaw;

-- Compression actually achieved per column. LowCardinality columns should show
-- a dramatic ratio; `path` and `referrer` will not. If a column you expected to
-- be cheap is not, that is a schema bug worth fixing before you load 10M rows.
SELECT
    name,
    formatReadableSize(sum(data_compressed_bytes))   AS compressed,
    formatReadableSize(sum(data_uncompressed_bytes)) AS raw,
    round(sum(data_uncompressed_bytes) / nullIf(sum(data_compressed_bytes), 0), 1) AS ratio
FROM system.columns
WHERE table = 'events' AND database = currentDatabase()
GROUP BY name
ORDER BY sum(data_compressed_bytes) DESC;
