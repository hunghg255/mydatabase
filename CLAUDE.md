# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

mydatabase is a native desktop database client (SQLite, PostgreSQL, MySQL,
SQL Server, Oracle, Redis, ClickHouse, MongoDB, DuckDB, Cassandra, SeaweedFS) written in
**Zig 0.17.0** on top of the sibling framework **myzig** (`../myzig`, a path
dependency in `build.zig.zon`). The UI is myzig's GPU-drawn immediate-mode UI
(`myzig.ui`). There is no webview and no JavaScript. It is modeled on TablePro,
but none of TablePro's code is used.

## Commands

```sh
zig build run                                    # run the app (needs ../myzig)
zig build test                                   # all tests
zig test src/safety.zig --test-filter "verdicts" # one dependency-free file (std only)
zig build -Doptimize=ReleaseSmall -Dstrip=true   # small release exe
zig build -Dwindows-gui=true                     # Windows build without a console
```

- `build.zig` has no test-filter option, and its test run takes no extra
  arguments. You can run a single file with `zig test` only if it imports
  nothing but `std` (`safety.zig`, `sqlsplit.zig`). Files that import
  `myzig`, `sqlite` or `mainthread` (directly or through the driver) need
  `zig build test`.
- Tests are found through the `test { _ = @import(...) }` block at the bottom
  of `src/main.zig`. When you add a file that has tests, add it to that block
  or its tests won't run.
- Headless check: never open real windows to verify UI changes. Never run the
  exe without `--myzig-snapshot`, not even with `--help`: it opens the real app,
  which reconnects to the user's last connection. Run it with myzig's flags and
  inspect the PNG:
  `zig-out/bin/mydatabase --myzig-snapshot=shot.png --myzig-script="click:Open Sample Database;click:customers"`
- `myzig.zon` holds the app metadata for the myzig CLI (`myzig dev`,
  `myzig build`). That build passes `-Dstrip` and `-Dwin32-res`.
- SQLite is loaded from the system library (`winsqlite3.dll`, `libsqlite3`)
  through the `myzig/plugins/sqlite` plugin, so nothing is linked or bundled.

## Architecture

**Flow**: `main.zig` keeps what the windows share (`app_window.Shared`: the
store, the MCP server) and the list of windows. Each window is an
`app_window.Win`. A Win shows `Welcome` (the saved connections) until a
connection opens in a thread (`connect_job.zig`), then a `Session`: the
workspace with the toolbar, sidebar (`session_sidebar.zig`) and tab bar. A Win
holds several Sessions, one showing, with a strip to switch between them; only
the one showing is drawn, and what its tabs run goes on in the background. When
`Session.disconnect` is set, that session closes. Each frame is a `view(c: *ui.Context)` call down the tree. A
view returns what the user did (for example, `Welcome.view` returns a tagged
union of actions) instead of calling back up.

**Driver layer**: `driver.zig` is the engine-neutral interface. It defines
`Conn` (with a `VTable`), `ResultSet` (cells as text, owned by an arena),
`Kind` and `Dialect`. A `Dialect` holds the quote character, the row id
(`rowid`/`ctid` plus its cast) and whether placeholders are `?` or `$n`.

Drivers:
- `sqlite_driver.zig` uses the sqlite plugin.
- `pg_driver.zig` and `pg_proto.zig` are PostgreSQL wire v3, with SCRAM,
  extended query and CancelRequest.
- `mysql_driver.zig` and `mysql_proto.zig` use COM_QUERY with `?` written in
  as escaped literals, and KILL QUERY to cancel.
- `redis_driver.zig` speaks RESP2. Its "tables" are the keys (SCAN) and its
  statements are command lines; `Kind.sql()` is false for it. Its keys open
  in `key_tab.zig`.
- `clickhouse_driver.zig` uses the HTTP interface through
  `std.http.Client`.
- `seaweed_driver.zig` uses a SeaweedFS filer's HTTP interface. Its "tables"
  are the entries of a folder, its "schemas" the folders, and its statements
  command lines (`seaweed_command.zig`, which also judges them for Safe Mode).
  `Kind.sql()` is false for it.
- `mongo_driver.zig` and `bson.zig` speak OP_MSG. Statements are
  mongosh-style calls (`db.users.find({...})`) turned into commands.
  `Kind.sql()` is false for it, and a collection opens as a query tab.
- `duckdb_driver.zig` loads DuckDB's C API at run time (kernel32 or
  dlopen, like the sqlite plugin). Its test skips without the library.
- `cassandra_driver.zig` and `cql_proto.zig` are the CQL native protocol
  v4. `Kind.tableTabs()` is false for it, so tables open as query tabs.
- `mssql_driver.zig` and `tds_proto.zig` are TDS 7.4. `tds_tls.zig` is
  the shim that carries the TLS handshake in PRELOGIN packets
  (`Transport.startTlsOver`). A bare `BEGIN` becomes `BEGIN TRANSACTION`.
- `oracle_driver.zig` uses OCI, from the user's Instant Client, loaded at
  run time (`oracle_api.zig`; `dynlib.zig` is the loader it shares with
  DuckDB). `oracle_sql.zig` needs no client: connect descriptors, how a
  statement must end, and scripts split with PL/SQL blocks whole. It logs in
  once per open, since failed logins can lock the user. It has no fake
  server; its test only checks a refused connection, and skips without
  the library.
- `Dialect.paging` says how the table tab reads a page: LIMIT, OFFSET/FETCH
  or ROWNUM (Oracle before 12c, chosen from the server's version).
- `driver.interpolate` writes `?` in as literals for engines without
  bound parameters.

Optional VTable entries have defaults: `alive` (the connection is still
there), `schemas` / `use_schema`, `estimate_rows`, `comments`, `referencing`,
`table_comments` and `take_output`.

`masking.zig`'s `wrap` puts a connection's mask rules on every result, as a
`Conn` around the engine's. `connect.open` applies it, so nothing past that
point sees the stored values of a masked column. Its VTable must forward each
optional entry a driver can have. Columns named `__rowid` or starting `mydb_`
are the app's own, and no rule touches them.

The network drivers read and write through `transport.zig`, which is TCP with
optional `std.crypto.tls`.

`connect.zig` maps a `store.Saved` to a driver. It keeps passwords in
`myzig.secrets` (accounts `connection-<id>`, `ssh-<id>`, `proxy-<id>`).
`openTunneled` goes through a tunnel command, `socks_tunnel.zig` or `ssh_tunnel.zig`
and returns the effective Saved: 127.0.0.1 and the local port. An SSH password reaches
ssh through its askpass: `main` prints `MYDATABASE_ASKPASS` and leaves. A tunnel
command is never taken from an imported file, as a file must not run programs.

To add an engine, write one driver file that implements `Conn.VTable`, then
add it to `Kind` and to `connect.open`.

The drivers are tested against in-process fake servers (`pg_test.zig`,
`mysql_test.zig`, `redis_test.zig`, `mongo_test.zig`, `cassandra_test.zig`,
`mssql_test.zig`, `seaweed_test.zig`).

**Shared state**: `env.zig`'s `Env` is what every tab of a session shares: the
conn, store, toasts, window, clock and the `background` flag. Use `Env.run` or
`Env.exec` for SQL so that the statement is recorded in the query history.
Setting `env.schema_dirty` makes the sidebar reload the schema.

**Background queries**: `worker.zig`'s `Job` runs a query tab's statements on
a thread and posts the outcomes back with the `mainthread` plugin. The job
stops at the first error, and `cancel` calls `Conn.interrupt`. A query tab
uses a second connection of its own when `connect.canOpenTwice` allows it
(not for `:memory:`). If a tab closes while its job runs, `abandon` makes the
job free itself. In headless runs `background` is false, so jobs run
synchronously and scripts can read the results right away.

**Safe Mode**: `safety.zig` classifies statements by their words (outside
strings and comments) and gives a verdict of `run`, `confirm` or `refuse`.
The verdict depends on the connection's `Level`, which is stored on
`store.Saved`. Query tabs check it before they run anything.

**Persistence**: `store.zig` keeps the connections and the history in
`mydatabase.json` in the app data dir (`myzig.appPath(.data, ...)`). The
sample database is `sample.db` in the same dir.

A query tab's lower half is `query_results.zig`.

**Table tabs** (`table_tab.zig`, `table_actions.zig`, `filter_bar.zig`):
- Data is paged and sorted server-side. It is filtered by `filter_bar.zig`'s
  rules plus a raw WHERE.
- Edits are pending in `changes.zig` (undo/redo) and drawn by the grid's
  `Overlay`.
- Save turns them into statements with a `changes.Key`: the row id, or the
  table's primary key columns. Tables without either are read-only. The
  statements run in one transaction. `Dialect.key_first` prefers the primary
  key and keeps the row id for tables without one (Oracle's ROWID).
- `Dialect.counts_slowly` skips count(*) until asked: `CountKind` says whether
  the total is counted, estimated or just what was seen.
- Rows are read off the main thread by `table_load.zig`, on a connection of the
  tab's own: the page first, shown as it arrives, then count(*). One read runs at
  a time; a new one cancels it. `reload` returns before the rows are there, except
  in headless runs and where `connect.canOpenTwice` is false. While a page is on
  its way, `editable` is false so no edit lands on rows about to go.
  A write on the main thread calls `Env.stopCounts` first: a SQLite file can't
  commit under a reader. Those counts start again after it.

**Structure**: `structure_edit.zig` builds DDL with `ddl.zig` (a SQLite
rebuild, or `Dialect.ddl`'s way for the others) and always shows a review first.

**Other features**:
- Server Dashboard: `dashboard_sql.zig` (each engine's SQL, pure) and
  `dashboard_view.zig` (a connection and a `worker.Job` of its own). It chooses
  the same session again after a read, so a Stop can't land on another.
- `:name` parameters: `query_params.zig` (pure) and `query_params_view.zig`.
- Grid dialogs: `row_details.zig`, and `related_rows.zig` on table tabs.
- Search Data: `db_search.zig` (SQL per engine, pure, and its job) and
  `db_search_view.zig`. It leaves masked columns out.
- `object_sql.zig`: statements a table's menu writes into a query tab, and the
  Tools menu's reads. `explain_plan.zig` turns each engine's EXPLAIN into a tree.
- `join_builder.zig`, `result_compare.zig`, `transfer.zig` (a table to another
  connection), `cell_view.zig` (Display As, JSON tree, hex, PNG), `grid_find.zig`,
  `data_file.zig` (rows from CSV, JSON and workbooks to import).
- `session_tabs.zig`: the tab bar, pinning, reopening closed tabs, back and
  forward, preview tabs.
- The grid's parts: `grid_menu.zig` (the cell menu, copying), `grid_frozen.zig`
  (frozen columns drawn over the scrolled table), `grid_marks.zig` (extra sort keys,
  highlight rules, UUIDs), `highlight_view.zig`, `fk_picker.zig`.
- `test_rows.zig` (a script of made-up INSERTs), `transfer_ddl.zig` (a table for a
  copy's target), `data_open.zig` (a file into in-memory SQLite), `backup.zig`,
  `parquet.zig`, `conn_import.zig` (DBeaver's file), `cli.zig` (arguments and links),
  `keymap.zig` (keys a user can change), `editor_keys.zig` (Emacs, syntax palettes),
  `ai_commands.zig` (slash commands, `@` mentions).
- The manual is `docs/` (VitePress). Its pictures are taken with `--myzig-snapshot`.
- Data dictionary: `data_dictionary.zig` (reads and renders, pure but for its
  `read`) and `data_dictionary_view.zig` (a thread, on a connection of its own).
- At launch `Win.restore` reconnects on its own only to a Read-Only connection; others
  get `reopenBar`. `cli.parse` makes `--help`, `--version` and unknown options leave
  before anything opens. Headless runs have an empty store of their own.
- `quick_open.zig` (myzig's command palette), `conn_url.zig` (connection URLs).
- Export: `export_view.zig`, with formats from `formats.zig` and workbooks from
  `xlsx.zig` (its own zip). Every row is read by a `worker.Job`.
- A grid's summary of the cells chosen: `grid_summary.zig` (exact decimals).
- `driver.rowLimit()` is what a statement keeps, per thread: `Job.row_limit` sets
  it, for Fetch All and exports. Drivers read it, never `max_rows`.
- `Conn.takeOutput`: what the last statement printed (`oracle_output.zig`).
  `Job.collect_output` asks for it, so only query tabs pay the round trip.
  It stays out of the history and the assistant, since it can hold rows.
- CSV import: `import_view.zig`.
- Editor completion, formatting and files: `completion.zig`,
  `sqlformat.zig`, `editor_tools.zig`.
- Vim mode: `vim.zig`, a key-by-key state machine over the editor's text
  (on when `Prefs.vim` is set).
- Column layout: the grid's order, widths and hidden columns, kept per
  connection and table in `store.layouts`.
- ER diagram: `er_view.zig`.
- AI assistant: `ai_client.zig` (raw HTTP to the Claude API or OpenAI, in a
  thread; `Prefs.ai_provider` chooses) and
  `ai_view.zig` (asks consent once per session, and never sends rows).
- MCP server: `mcp_server.zig` (127.0.0.1, bearer token, read-only through
  `safety.isRead`).

`sqlsplit.zig` splits SQL into statements for the editor. It skips strings
and comments and keeps trigger bodies whole.

## Conventions

These follow myzig's rules (see `../myzig/CLAUDE.md` and
`../myzig/docs/architecture.md` for the framework):

- Use Zig 0.17.0 APIs only: `std.process.Init` in `main`, `std.Io` for time,
  files and threads. Don't use older idioms. The project skills `zig-0-17`,
  `zig-best-practice` and `zig-tiger-style` in `.claude/skills/` cover this.
- Don't use C: no `@cImport` and no `.c` files.
- Keep files small and split by responsibility. myzig caps files at 600
  lines, and the files here are well under that.
- Doc comments (`//!` at the top of a file, `///` on declarations) say *what*
  a thing is, in short plain sentences. Match that style.
- Tests that need a database open SQLite at `:memory:` and return
  `error.SkipZigTest` if the library is missing. Use `std.testing.io` for the
  `Io`.
