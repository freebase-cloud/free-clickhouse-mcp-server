# Examples — a web-analytics event stream

Four files. Two of them are SQL you paste into `events_query` (or the HTTP interface); one is a
loader that generates a few hundred thousand realistic rows; one is the materialized-view set
you add once the raw queries get slow.

```
schema.sql             events, sessions, campaigns — plus a compression audit
load_events.mjs        Node — synthetic traffic, batched JSONEachRow inserts
analytics.sql          nine queries: funnel, retention, argMax, PREWHERE, query_log
materialized_views.sql AggregatingMergeTree and SummingMergeTree rollups, with backfill
```

## Order

```bash
# 1. create the tables
#    paste schema.sql through your MCP client, or:
curl "$CLICKHOUSE_URL/?query=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(open("schema.sql").read()))')" -X POST

# 2. load data
export CLICKHOUSE_URL="https://HOST"
node load_events.mjs --days 14 --sessions 4000

# 3. ask questions
#    analytics.sql, one statement at a time

# 4. once step 3 feels slow, add the rollups
#    materialized_views.sql — including the backfill at the bottom
```

Node 18 or newer; `load_events.mjs` uses the built-in `fetch` and `node:util`'s `parseArgs`, so
there is nothing to install.

## `load_events.mjs`

```bash
node load_events.mjs                                  # 4000 sessions, 14 days
node load_events.mjs --days 60 --sessions 25000       # ~150k events
node load_events.mjs --site blog --batch 10000
```

Auth, if your instance needs it, is read from `CLICKHOUSE_USER` and `CLICKHOUSE_PASSWORD` and
sent as `X-ClickHouse-User` / `X-ClickHouse-Key` headers. Nothing is hardcoded and nothing is
written to disk.

Two things in this script are worth copying into your own loader:

**Batching.** Rows accumulate in a buffer and go out 5,000 at a time. ClickHouse creates one
part per `INSERT` and merges parts in the background — a loop of single-row inserts produces
thousands of tiny parts and a merge queue that never drains. The script prints the active part
count at the end so you can see the effect; try `--batch 50` on a small run and watch it climb.

**`JSONEachRow` format.** One JSON object per line, no enclosing array, no commas between
objects. It's the least fiddly bulk format for a language with a JSON serialiser, and unlike
CSV it doesn't care about column order.

The generator is deterministic — a fixed-seed xorshift — so the same flags produce the same
dataset, which makes it possible to diff query results across schema changes. It also builds in
correlations worth querying for: paid and email traffic clicks through more often, direct
traffic converts better, and mobile is over-represented.

## `analytics.sql`

Nine blocks, each labelled with the ClickHouse-specific feature it depends on:

| # | Question | Feature |
|---|---|---|
| 1 | Daily traffic | sort-key pruning, `uniq` vs `uniqExact` |
| 2 | Top three pages per section | `LIMIT n BY` |
| 3 | Conversion funnel | `windowFunnel(window)(ts, …)` |
| 4 | Cohort retention | `retention(…)` returning an array |
| 5 | Last action per user | `argMax` |
| 6 | Deduplicating `ReplacingMergeTree` | `FINAL` vs `argMax`, with timings |
| 7 | Filter cheap before expensive | `PREWHERE` |
| 8 | Campaign ROAS | join with the small table on the right |
| 9 | Why was that slow? | `system.query_log` |

Block 6 is the one to read twice. `FINAL` gives a correct answer and forces a merge at read
time; the `argMax` version gives the same answer in one pass. Dashboards should use the second.

Block 9 answers the question you'll actually have. Before concluding the instance is slow,
check `read_rows` and `read_bytes` for the query — if a fortnight's filter read the whole table,
the `ORDER BY` is wrong, not the hardware.

## `materialized_views.sql`

The trap, restated because it catches everyone: a ClickHouse materialized view is an insert
trigger. It only sees rows inserted *after* it exists. Creating one over a populated table
gives you an empty rollup that quietly diverges from the raw data until someone reconciles the
numbers.

The file therefore ends with two things: an explicit backfill (`INSERT INTO <target> SELECT …`,
into the target table, not the view) and a reconciliation query that compares the rollup against
the raw table. Run the second one after every backfill — a double-counted backfill produces
numbers that are wrong by a plausible-looking margin.

It also shows both engine choices side by side: `AggregatingMergeTree` with `uniqState` /
`uniqMerge` when you need distinct counts, and `SummingMergeTree` when every measure is additive
and you can skip aggregate state entirely.
