-- Free ClickHouse instance: https://freebase.cloud/free-clickhouse-cloud-instance
-- The questions a web analytics dataset actually gets asked, in ClickHouse 24.1
-- SQL. Run schema.sql and load_events.mjs first.
--
-- Each query names the ClickHouse-specific thing it depends on, because that is
-- usually the part an agent writing generic SQL will miss.

-- ===========================================================================
-- 1. Daily traffic. Depends on: the ORDER BY prefix (site, event_date).
-- ===========================================================================
SELECT
    event_date,
    count()                       AS events,
    uniq(session_id)              AS sessions,       -- approximate, cheap
    uniq(user_id)                 AS visitors,
    round(avg(duration_ms) / 1000, 2) AS avg_seconds
FROM events
WHERE site = 'shop' AND event_date >= today() - 14
GROUP BY event_date
ORDER BY event_date;

-- uniq() is a HyperLogLog sketch. When the number has to be defensible —
-- a billing report, an SLA — use uniqExact() and pay for it.
SELECT uniq(user_id) AS approx, uniqExact(user_id) AS exact
FROM events WHERE site = 'shop' AND event_date >= today() - 14;


-- ===========================================================================
-- 2. Top pages, three per section. Depends on: LIMIT n BY, which has no
--    standard-SQL equivalent and replaces row_number() + an outer filter.
-- ===========================================================================
SELECT
    splitByChar('/', path)[2] AS section,
    path,
    count()          AS views,
    uniq(session_id) AS sessions
FROM events
WHERE site = 'shop' AND event_type = 'page_view' AND event_date >= today() - 7
GROUP BY section, path
ORDER BY section ASC, views DESC
LIMIT 3 BY section;


-- ===========================================================================
-- 3. Conversion funnel. Depends on: windowFunnel(window_seconds)(timestamp, ...)
--    which returns, per user, the deepest prefix of the condition list they
--    completed in order within the window.
-- ===========================================================================
SELECT
    level,
    count()                                             AS users,
    round(100 * count() / sum(count()) OVER (), 1)      AS pct
FROM
(
    SELECT
        user_id,
        windowFunnel(3600)(
            event_time,
            event_type = 'page_view',
            event_type = 'click',
            event_type = 'purchase'
        ) AS level
    FROM events
    WHERE site = 'shop' AND event_date >= today() - 30
    GROUP BY user_id
)
GROUP BY level
ORDER BY level DESC;

-- Same shape, split by acquisition channel, which is the version anyone
-- actually wants.
SELECT
    channel,
    countIf(level >= 1) AS reached_page,
    countIf(level >= 2) AS reached_click,
    countIf(level >= 3) AS purchased,
    round(100 * purchased / nullIf(reached_page, 0), 1) AS conversion_pct
FROM
(
    SELECT
        user_id,
        any(channel) AS channel,
        windowFunnel(3600)(
            event_time,
            event_type = 'page_view',
            event_type = 'click',
            event_type = 'purchase'
        ) AS level
    FROM events
    WHERE site = 'shop' AND event_date >= today() - 30
    GROUP BY user_id
)
GROUP BY channel
ORDER BY conversion_pct DESC;


-- ===========================================================================
-- 4. Retention. Depends on: retention(cond0, cond1, ...) — every condition is
--    evaluated relative to cond0 being true for that user.
-- ===========================================================================
SELECT
    sum(r[1]) AS day0,
    sum(r[2]) AS day1,
    sum(r[3]) AS day7,
    sum(r[4]) AS day30,
    round(100 * day7  / nullIf(day0, 0), 1) AS pct_day7,
    round(100 * day30 / nullIf(day0, 0), 1) AS pct_day30
FROM
(
    SELECT
        user_id,
        retention(
            event_date =  toDate('2024-03-01'),
            event_date =  toDate('2024-03-02'),
            event_date =  toDate('2024-03-08'),
            event_date =  toDate('2024-03-31')
        ) AS r
    FROM events
    WHERE site = 'shop' AND event_date BETWEEN '2024-03-01' AND '2024-03-31'
    GROUP BY user_id
);


-- ===========================================================================
-- 5. Last action per user. Depends on: argMax, which returns the value of the
--    first argument at the row maximising the second. One pass, no self-join.
-- ===========================================================================
SELECT
    user_id,
    argMax(path, event_time)       AS last_path,
    argMax(event_type, event_time) AS last_action,
    max(event_time)                AS last_seen,
    count()                        AS events_today
FROM events
WHERE site = 'shop' AND event_date = today()
GROUP BY user_id
ORDER BY last_seen DESC
LIMIT 20;


-- ===========================================================================
-- 6. Deduplicating a ReplacingMergeTree. Two ways, and the difference matters.
-- ===========================================================================

-- The obvious way. Correct, and it forces a merge at read time — avoid on
-- anything large or frequently queried.
SELECT count(), countIf(converted = 1) AS conversions
FROM sessions FINAL
WHERE site = 'shop' AND started_at >= now() - INTERVAL 7 DAY;

-- The fast way: do the deduplication yourself with argMax on the version
-- column. Reads once, no merge, and it is what you should put in a dashboard.
SELECT count() AS sessions, countIf(latest_converted = 1) AS conversions
FROM
(
    SELECT
        session_id,
        argMax(converted, updated_at) AS latest_converted
    FROM sessions
    WHERE site = 'shop' AND started_at >= now() - INTERVAL 7 DAY
    GROUP BY session_id
);


-- ===========================================================================
-- 7. PREWHERE. Filter on the cheap column before reading the expensive ones.
--    ClickHouse often does this automatically; being explicit is free.
-- ===========================================================================
SELECT event_date, path, referrer, duration_ms
FROM events
PREWHERE event_type = 'purchase'          -- LowCardinality, tiny to read
WHERE referrer LIKE '%news%'              -- String, only read for surviving rows
  AND event_date >= today() - 30
LIMIT 100;


-- ===========================================================================
-- 8. Joining the dimension table. Small table on the RIGHT — ClickHouse builds
--    the hash table from the right side and holds it in memory.
-- ===========================================================================
SELECT
    c.name                              AS campaign,
    count()                             AS events,
    sum(e.revenue_cents) / 100          AS revenue,
    round(sum(e.revenue_cents) / nullIf(any(c.budget_cents), 0), 3) AS roas
FROM events AS e
INNER JOIN campaigns AS c ON e.channel = c.channel
WHERE e.site = 'shop' AND e.event_date >= today() - 30
GROUP BY campaign
ORDER BY revenue DESC;


-- ===========================================================================
-- 9. What did that query cost? system.query_log is the honest answer to
--    "is the free tier slow or is my query bad?"
-- ===========================================================================
SELECT
    event_time,
    round(query_duration_ms / 1000, 2)     AS seconds,
    formatReadableSize(read_bytes)         AS read,
    formatReadableQuantity(read_rows)      AS rows,
    formatReadableSize(memory_usage)       AS memory,
    substring(query, 1, 90)                AS query
FROM system.query_log
WHERE type = 'QueryFinish' AND event_time >= now() - INTERVAL 1 HOUR
ORDER BY query_duration_ms DESC
LIMIT 10;
