# pgBlitzAudit Collect

`pgBlitzAudit Collect` is a zero-knowledge PostgreSQL assessment collector: it captures the metadata and statistics an auditor needs without extracting application data.

## What it collects

- **Catalog metadata**: databases, schemas, tables, columns, indexes, constraints, unindexed foreign keys, sequences, views, materialized views, functions, triggers, policies, rules, extensions, tablespaces, roles, key settings, planner statistics, and bloat estimates.
- **Statistics**: `pg_stat_statements` aggregates (query text is normalized by PostgreSQL), table and index activity, `pg_stat_bgwriter`, `pg_stat_database`, replication, replication slots, activity summary, lock summary, blocking sessions, bloat estimates, duplicate/unused indexes, missing-index candidates, archiver status, and vacuum progress.
- **Schema DDL**: `pg_dump --schema-only` per database. On PostgreSQL 18+, a separate `pg_dump --statistics-only` output is also produced.
- **Buffer pool** (optional, requires `pg_buffercache` extension and `pg_monitor`): `buffer_bytes`, `occupied_bytes`, `hot_bytes` (pages with `usagecount >= 2`), `hit_ratio_pct` (from `pg_stat_database`). Falls back to `_present: false` with a reason when prerequisites are missing.
- **Plan / CPU attribution** (optional, zero-knowledge, version-split): `pg_stat_monitor` (Percona) — `cpu_user_time`/`cpu_sys_time`, `query_plan`/`planid`, `relations`, `bucket_start_time`, `client_ip`, `application_name`, `top_queryid` (primary on PG19+; `parallel_workers_*` / `generic|custom_plan_calls` only PG19+); `pg_stat_plans` (pganalyze) — `planid`, `calls`, `total_exec_time` per plan (PG16-18 only, not reliable below PG16). Each family is emitted as `_present: false` with a reason when the extension is not installed, never an empty field.
- **OS health** (`sys_collect.sh`): CPU, load, memory, huge pages, disk, I/O, mounts, kernel parameters, network interfaces and throughput, sockets, top processes, services, security posture, Docker stats, and kernel/OOM events.

It never collects table row data, query literals, password hashes, or connection strings. Role passwords are represented only by hash type (`SCRAM-SHA-256`, `MD5_WEAK`, `NOPASSWORD`, or `OTHER`); database targets are recorded as `host:port`, without credentials.

## Requirements

- PostgreSQL 12 or later.
- `psql` and `pg_dump` on the machine running the collector (or inside the Docker container when using the Docker option). Use a `pg_dump` version matching the server major version.
- Optional `pg_stat_statements`: unlocks query-level calls, latency, CPU, I/O, WAL, and planning statistics. Without it, the `stat_statements` section is `null` and the rest of the bundle is unaffected.
- Optional `track_io_timing`: adds I/O wait timing to `pg_stat_statements`. Without it, timing columns are zero or unavailable.
- Optional `pg_buffercache`: enables the `buffer_pool` family (`buffer_bytes`, `occupied_bytes`, `hot_bytes`). Requires `CREATE EXTENSION pg_buffercache;` per database. Without it, `buffer_pool` is `_present: false`.
- `track_counts` stays at its PostgreSQL default (`on`) for table and index statistics.

## Handing this to a client

`make-client-kit.sh` builds a zip with only what a client needs: both
collectors, the dump SQL, both acceptance tests, the collection guide and a
checksum file.

```bash
./make-client-kit.sh --version 2.0
# dist/pgblitzaudit-kit-2.0.zip  + SHA-256
```

The guide inside, [docs/collection-guide.md](docs/collection-guide.md), is
written for the client's DBA: grants, one command per platform, verification,
packaging, and the table of what leaves their server for their security
reviewer.

## Quick start: Linux, macOS, WSL

```bash
export PGPASSWORD='...'
bash zk_collect.sh --host db.example.com --user audit_reader
```

The collector writes a new directory in the current directory. Use `--database appdb` for a single database, `--port` for a non-default port, or `--output-dir` to choose the destination. Run `bash zk_collect.sh --help` for all options.

## Quick start: Windows

```powershell
$env:PGPASSWORD = "..."
.\zk_collect.ps1 -PgHost db.example.com -User audit_reader
```

The PowerShell collector behaves like the bash one: it collects **every connectable database** by default. Use `-Database appdb` for one database, `-Databases "app,reporting"` for a specific list, `-OutputDir` to choose the destination, and `-NoSchemaDump` / `-NoStatDump` to skip those steps.

## Docker

When PostgreSQL runs in a container, run the collector against that container so `psql` and `pg_dump` execute inside it:

```bash
bash zk_collect.sh --docker-container pg-prod --user postgres
```

```powershell
.\zk_collect.ps1 -DockerContainer pg-prod -User postgres
```

The container must provide `psql` and `pg_dump`; the official PostgreSQL images do.

## Required privileges

The collector needs monitoring access. As a superuser, grant these to a dedicated login role:

```sql
GRANT pg_read_all_stats TO audit_reader;
GRANT pg_monitor        TO audit_reader;
```

The role also needs `CONNECT` on each database it should inspect. Membership in `pg_monitor` includes `pg_read_all_stats`, but both grants are shown for clarity.

## What you get

Both collectors create a bundle per run:

```text
zk_audit_PG17_20261024_143000/
  catalog_db_appdb.json
  stat_db_appdb.json
  buffer_pool_db_appdb.json
  schema_dump_appdb.sql
  statistics_dump_appdb.sql
  catalog_db_postgres.json
  stat_db_postgres.json
  buffer_pool_db_postgres.json
  schema_dump_postgres.sql
  statistics_dump_postgres.sql
  manifest.json
```

File naming is per database: `catalog_db_<database>.json`, `stat_db_<database>.json`, `buffer_pool_db_<database>.json` (optional), `schema_dump_<database>.sql`, and `statistics_dump_<database>.sql`. On PostgreSQL 17 and earlier, `statistics_dump_<database>.sql` contains a short explanatory note because `--statistics-only` requires PostgreSQL 18.

Expect roughly 250-400 KB per database, or about 700 KB-1.2 MB for three databases.

`manifest.json` contains:

```json
{
  "zk_audit_version": "2.0",
  "generated_at": "2026-10-24T14:30:00Z",
  "pg_version": "PostgreSQL 17.4 ...",
  "pg_major": 17,
  "host": "db.example.com:5432",
  "databases": ["appdb", "postgres"],
  "files": [
    {"name": "catalog_db_appdb.json", "size_bytes": 182344, "modified": "2026-10-24T14:30:01Z"}
  ]
}
```

Both collectors produce this same layout and the same manifest fields. The only difference is the `host` value: `docker:<container>` when run with the Docker option, `host:port` otherwise.

## What to do with the bundle

Zip the bundle directory and send it to your auditor or consultant:

```bash
zip -r zk_audit_PG17_20261024_143000.zip zk_audit_PG17_20261024_143000
```

Report generation happens off-site and needs no further access to the server.

## Version compatibility

PostgreSQL **10 through 18** are supported. This is measured, not assumed: a
1 559-database fleet running 10.3 to 17.6 was collected without a single empty
bundle after the guards below were added.

The SQL adapts at run time instead of branching on documentation:

- `psql` `\if` blocks cover columns that appear in later releases
  (`attgenerated` in 12+, `prokind` in 11+, `checksum_failures` in 12+). The
  branch that is not taken is never parsed, so the script runs on every version.
- `pg_relation_size` is called by OID, because the regclass form is refused on
  some 10.x builds for a role without CREATE on the schema.
- Table spaces are filtered with `has_tablespace_privilege(oid, 'CREATE')`:
  calling `pg_tablespace_size('pg_global')` on 10.3 raises *permission denied*
  and emptied every file on that instance.

Both collectors name the bundle with the detected major version, for example
`zk_audit_PG17_20261024_143000`, and `manifest.json` records the full server
version.

## Verify a bundle

`tests/battle-test.ps1` checks a bundle for the failure modes that a "it ran
fine" test misses — unparseable JSON, a byte-order mark, SQL error text written
where a snapshot should be, files listed in the manifest that are missing or the
wrong size, truncated per-database snapshots, and leaked password hashes:

```powershell
.\tests\battle-test.ps1 -Bundle .\zk_audit_PG17_20261024_143000
```

It also verifies the other bundle dialect (myblitzaudit), so one script covers
both product lines. Exit code 0 means every check passed; the run writes
`battle-test-evidence.json` into the bundle with the PowerShell version, the OS,
the file inventory and any findings, so the result travels as evidence.

## Troubleshooting

- **`pg_stat_statements` is not installed or not preloaded**: the `stat_statements` section comes back empty (`null`), not as an error. Enable it with `shared_preload_libraries = 'pg_stat_statements'`, restart PostgreSQL, then run `CREATE EXTENSION IF NOT EXISTS pg_stat_statements;` in each database you collect.
  The two conditions are not the same and only one of them is visible in the
  catalogue. A database can hold the extension while the library was never
  preloaded; reading the view then fails with *pg_stat_statements must be loaded
  via shared_preload_libraries* and, before this was fixed, `psql` wrote a
  **zero-byte** statistics file, losing the whole section rather than one part of
  it. The guard now requires the GUC `pg_stat_statements.max`, which exists only
  when the module is actually loaded.
- **Permission denied on a section**: sections the role cannot read degrade to `N/A` in the report instead of failing the run. Grant `pg_monitor` and `pg_read_all_stats` to reduce gaps.
- **`pg_dump: server version mismatch`**: install the client tools for the server major version, or run the collector inside the database container with `--docker-container`.
- **Nothing is collected**: verify the role can connect (`psql -h <host> -U <user> -d postgres`) and that `psql` and `pg_dump` are on `PATH`.

## Roadmap

- **TimescaleDB index lifecycle** - the unused-index list is dominated by chunk
  indexes, and a chunk index must never be dropped on its own. Report, JSON and
  any future remediation helper have to resolve them through the hypertable
  index. See [docs/roadmap-timescale-indexes.md](docs/roadmap-timescale-indexes.md).

## License

MIT. See [LICENSE](LICENSE).

Issues and pull requests are welcome.
