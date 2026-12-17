# Roadmap - TimescaleDB index lifecycle in the audit chain

Status: **noted, not implemented**. Added 2026-12-01, after the Evolta audit.

## The problem

The engine reports every index with `idx_scan = 0` as unused, with its size. On a
TimescaleDB database that list is dominated by chunk indexes. On a real 1 TB
instance, 6,371 of the 6,467 unused indexes were chunk indexes living in
`_timescaledb_internal`, and they accounted for 74.5 GB out of 94.5 GB reported.

A reader who acts on the report as written will drop chunk indexes by name. That
is wrong twice over:

- A chunk index is created by TimescaleDB from a hypertable index. Dropping the
  chunk index directly leaves the hypertable's index definition out of sync with
  its chunks.
- New chunks keep being created and keep inheriting the index from the
  hypertable, so the drop does not stick.

The same reasoning applies to a plain partitioned table: what you drop is the
index on the parent, never the child index.

## What the report should do

1. Mark each index as regular or chunk, in the HTML and in the JSON.
2. For chunk indexes, aggregate by hypertable index (`hypertable_index_name` in
   `_timescaledb_catalog.chunk_index`) and report the total size of that index
   across all its chunks, not a per-chunk figure. A reader needs "this index
   costs 7.7 GB across 400 chunks", not 400 lines of 19 MB.
3. Never present a chunk index as a droppable object on its own.
4. Exclude primary keys, unique constraints and exclusion constraints from the
   droppable set. `is_primary` and `is_unique` are already collected;
   `is_exclusion` is not and would need adding.

## What a remediation helper should do

Out of scope for now. If one is built later, it must:

- refuse to run when the statistics are younger than 7 days. An index at
  `idx_scan = 0` over three hours is not an unused index;
- resolve every chunk index to its hypertable index before acting;
- drop a hypertable index only when **every** chunk of that index is unused;
- capture `pg_get_indexdef` for every candidate **before** dropping anything, so
  the change is reversible;
- emit `DROP INDEX CONCURRENTLY` for regular indexes, one statement per
  transaction, and never wrap them in a single transaction.

## What the collection should carry

- `is_exclusion` on each index, next to `is_primary` and `is_unique`.
- The hypertable index name for each chunk index, so the replay does not have to
  read `_timescaledb_catalog` itself.
- The statistics reset timestamp for the index section. The statements section
  already carries `stats_reset`; the index section needs the equivalent so the
  7-day guard is computable offline, from the bundle alone.
- The TimescaleDB version is already in the extensions section. A remediation
  helper should read it, since the chunk index handling changed across 2.x.

## Why this matters commercially

An audit that hands a client a list they can act on wrongly is worse than an
audit that says nothing. The 74.5 GB figure is the headline of the index finding;
if the remediation path drops chunk indexes, the client breaks their hypertables
and the finding costs them more than it saves.
