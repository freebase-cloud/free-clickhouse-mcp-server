#!/usr/bin/env node
// freebase.cloud — free cloud databases, MCP-ready: https://freebase.cloud
/**
 * Generates a synthetic web-analytics event stream and bulk-loads it over the
 * ClickHouse HTTP interface using JSONEachRow.
 *
 *   export CLICKHOUSE_URL="https://HOST"            # from the freebase.cloud dashboard
 *   export CLICKHOUSE_USER="default"                # optional
 *   export CLICKHOUSE_PASSWORD="YOUR_PASSWORD"      # optional
 *   node load_events.mjs --days 14 --sessions 4000
 *
 * Run schema.sql first.
 *
 * Batching is the whole point of this file. ClickHouse writes one part per
 * INSERT and merges parts in the background, so N single-row inserts produce N
 * tiny parts and a merge backlog. Batches of a few thousand rows are the
 * difference between a load that finishes and a table that never settles.
 */

import { randomUUID } from "node:crypto";
import { parseArgs } from "node:util";

const { values } = parseArgs({
  options: {
    days: { type: "string", default: "14" },
    sessions: { type: "string", default: "4000" },
    site: { type: "string", default: "shop" },
    batch: { type: "string", default: "5000" },
  },
});

const DAYS = Number(values.days);
const SESSIONS = Number(values.sessions);
const SITE = values.site;
const BATCH = Number(values.batch);

const base = process.env.CLICKHOUSE_URL;
if (!base) {
  console.error("Set CLICKHOUSE_URL, e.g. https://HOST");
  process.exit(1);
}

const CHANNELS = ["organic", "paid", "social", "direct", "email"];
const COUNTRIES = ["NL", "DE", "GB", "US", "BR", "IN", "ES"];
const DEVICES = ["desktop", "mobile", "mobile", "tablet"];
const PATHS = [
  "/", "/catalogue", "/catalogue/kettles", "/catalogue/grinders",
  "/product/burr-40", "/product/gooseneck-1l", "/basket", "/checkout",
  "/help/returns", "/blog/water-hardness",
];
const REFERRERS = [
  "", "https://news.example.org/coffee", "https://search.example.com/?q=grinder",
  "https://social.example.net/p/9912", "https://mail.example.com/campaign/spring",
];

// Deterministic PRNG so two runs with the same flags produce the same data.
let seed = 0x5eed1234;
function rnd() {
  seed ^= seed << 13; seed ^= seed >>> 17; seed ^= seed << 5;
  return ((seed >>> 0) % 1_000_000) / 1_000_000;
}
const pick = (arr) => arr[Math.floor(rnd() * arr.length)];
const between = (lo, hi) => lo + Math.floor(rnd() * (hi - lo));

function fmt(d) {
  // ClickHouse DateTime wants 'YYYY-MM-DD hh:mm:ss'.
  return d.toISOString().slice(0, 19).replace("T", " ");
}

/** One session expands into a short, plausible sequence of events. */
function* sessionEvents(userId) {
  const dayOffset = between(0, DAYS);
  const start = new Date(Date.now() - dayOffset * 86_400_000 - between(0, 86_400) * 1000);
  const sessionId = randomUUID();
  const channel = pick(CHANNELS);
  const country = pick(COUNTRIES);
  const device = pick(DEVICES);
  const referrer = channel === "direct" ? "" : pick(REFERRERS);

  const common = { site: SITE, user_id: userId, session_id: sessionId, channel, country, device, referrer };

  let t = start.getTime();
  const pageCount = between(1, 7);

  for (let i = 0; i < pageCount; i++) {
    t += between(4, 180) * 1000;
    yield {
      ...common,
      event_time: fmt(new Date(t)),
      event_type: "page_view",
      path: i === 0 ? "/" : pick(PATHS),
      duration_ms: between(800, 95_000),
      revenue_cents: 0,
    };
  }

  // Paid and email traffic clicks through more often; direct converts best.
  const clicks = rnd() < (channel === "paid" || channel === "email" ? 0.62 : 0.38);
  if (clicks) {
    t += between(2, 60) * 1000;
    yield { ...common, event_time: fmt(new Date(t)), event_type: "click", path: "/basket", duration_ms: between(200, 4000), revenue_cents: 0 };

    const buys = rnd() < (channel === "direct" ? 0.31 : 0.14);
    if (buys) {
      t += between(20, 400) * 1000;
      yield {
        ...common,
        event_time: fmt(new Date(t)),
        event_type: "purchase",
        path: "/checkout",
        duration_ms: between(3000, 60_000),
        revenue_cents: between(1_400, 24_900),
      };
    }
  }
}

function endpoint(query) {
  const url = new URL(base);
  url.searchParams.set("query", query);
  if (process.env.CLICKHOUSE_DATABASE) url.searchParams.set("database", process.env.CLICKHOUSE_DATABASE);
  return url;
}

function authHeaders() {
  const h = { "Content-Type": "application/json" };
  if (process.env.CLICKHOUSE_USER) h["X-ClickHouse-User"] = process.env.CLICKHOUSE_USER;
  if (process.env.CLICKHOUSE_PASSWORD) h["X-ClickHouse-Key"] = process.env.CLICKHOUSE_PASSWORD;
  return h;
}

async function insertBatch(rows) {
  // JSONEachRow: one JSON object per line, no enclosing array, no commas.
  const body = rows.map((r) => JSON.stringify(r)).join("\n");
  const res = await fetch(endpoint("INSERT INTO events FORMAT JSONEachRow"), {
    method: "POST",
    headers: authHeaders(),
    body,
  });
  if (!res.ok) throw new Error(`insert failed ${res.status}: ${(await res.text()).slice(0, 400)}`);
}

async function scalar(sql) {
  const res = await fetch(endpoint(sql), { method: "POST", headers: authHeaders(), body: "" });
  if (!res.ok) throw new Error(`query failed ${res.status}: ${(await res.text()).slice(0, 400)}`);
  return (await res.text()).trim();
}

async function main() {
  console.log(`clickhouse ${await scalar("SELECT version()")}`);
  console.log(`generating ~${SESSIONS} sessions over ${DAYS} days for site '${SITE}'`);

  let buffer = [];
  let total = 0;
  const started = Date.now();

  for (let i = 0; i < SESSIONS; i++) {
    const userId = 100_000 + between(0, Math.max(1, Math.floor(SESSIONS * 0.7)));
    for (const ev of sessionEvents(userId)) {
      buffer.push(ev);
      if (buffer.length >= BATCH) {
        await insertBatch(buffer);
        total += buffer.length;
        process.stdout.write(`\r  inserted ${total} rows`);
        buffer = [];
      }
    }
  }
  if (buffer.length) {
    await insertBatch(buffer);
    total += buffer.length;
  }

  const elapsed = ((Date.now() - started) / 1000).toFixed(1);
  console.log(`\r  inserted ${total} rows in ${elapsed}s\n`);

  const summary = await scalar(`
    SELECT event_type, count(), uniq(session_id)
    FROM events WHERE site = '${SITE}'
    GROUP BY event_type ORDER BY count() DESC
    FORMAT TSV`);
  console.log("event_type\tevents\tsessions");
  console.log(summary);

  const parts = await scalar(`
    SELECT count() FROM system.parts
    WHERE table = 'events' AND active AND database = currentDatabase()`);
  console.log(`\nactive parts: ${parts} (batching at ${BATCH} rows keeps this small)`);
}

main().catch((err) => {
  console.error("\n" + err.message);
  process.exit(1);
});
