# mydatabase

A native database client written in Zig with [myzig](../myzig). The UI is drawn
by myzig on the GPU, with no webview and no JavaScript. The PostgreSQL,
MySQL/MariaDB, SQL Server, Redis, ClickHouse, MongoDB, Cassandra and SeaweedFS drivers are pure Zig:
no C, and no client library to install. SQLite, DuckDB and Oracle use the
library on the system, loaded at run time. It is modeled on [TablePro](https://github.com/TableProApp/TablePro), but none
of TablePro's code is used. A few of its free features aren't here: see
[Not yet](#not-yet). The manual, with pictures, is in [docs](docs/) (VitePress).

## Features

**Connections**
- SQLite (the system's library), PostgreSQL (wire protocol v3: SCRAM-SHA-256,
  MD5, cleartext), MySQL / MariaDB (mysql_native_password,
  caching_sha2_password with RSA-OAEP full auth), Redis (RESP: a key browser
  by type, commands in the editor), ClickHouse (HTTP interface, read-only
  grid), MongoDB (OP_MSG and SCRAM-SHA-256; mongosh-style
  `db.users.find({...})`, insert/update/delete, aggregate), DuckDB (its C
  API from `duckdb.dll` / `libduckdb`, or the path in `MYDATABASE_DUCKDB`)
  SeaweedFS (the filer's HTTP interface: a folder browser, `ls`, `cat`,
  `upload` and more in the editor),
  Cassandra (native protocol v4, PasswordAuthenticator, paged results,
  keyspaces as schemas), SQL Server (TDS 7.4, SQL Server logins, TLS
  inside PRELOGIN, OFFSET/FETCH paging, Stop by attention) and Oracle (OCI
  from Oracle Instant Client: `oci.dll` on PATH, in `C:\oracle\instantclient*`,
  or the folder in `MYDATABASE_ORACLE`; service name or `sid:NAME`, PL/SQL
  blocks, a read-only transaction per statement on Read-Only connections).
- Connecting happens off the main thread, with Cancel. A lost connection
  shows a banner with Reconnect.
- A schema (PostgreSQL, Oracle), database (MySQL, SQL Server, ClickHouse,
  MongoDB) or keyspace (Cassandra) chooser in the sidebar.
- Several connections at once: a strip along the top switches between them
  (Ctrl+Alt+Left/Right), and + connects to another. New Window (Shift+Ctrl+N)
  opens another window.
- TLS (Off / Prefer / Require / Verify against the system's roots), SSH tunnels
  through the system's OpenSSH (agent, key or password, with saved profiles), SOCKS5
  proxies, and a tunnel command of your own. Imports never bring a command along.
- Import connections from DBeaver's `data-sources.json`. Open a saved connection or
  a file from the command line, or with a `mydatabase://connect/NAME` link.
- Passwords live in the OS credential store (`myzig.secrets`), never in the
  app's file.
- Groups, color tags, search, duplicate, and import/export as JSON (no
  secrets). Test before saving.
- Paste a connection URL (`postgres://`, `mysql://`, `oracle://`...) to fill in
  the form.
- Safe Mode per connection:
  - **Off** asks before DROP, TRUNCATE, and DELETE/UPDATE without WHERE.
  - **Confirm Writes** asks before every write.
  - **Read-Only** refuses writes.
- Masking per connection: rules on column names (`*email*`, `users.ssn`) hide
  values as Full, Last 4 Characters, Email, Stable Hash or NULL, in the grid,
  copies, exports and the MCP server. A grid with a masked column is
  read-only. A rule goes by the name a result reports, so `SELECT email AS
  contact` isn't masked, and it doesn't replace the database's permissions.

**Browse and edit**
- Paged grid (50–5000 rows, 50 at first) with server-side sort.
- Filters: per-column rules (=, ≠, <, >, contains, starts/ends with, IN, IS
  NULL...), match all or any, plus a raw WHERE.
- Inline editing, with Tab and Enter moving between cells. Changes stay
  pending (tinted) with undo/redo until you Save them in one transaction,
  after a review when Safe Mode or a bulk delete asks for one.
- Rows: add, duplicate, delete, paste TSV (Ctrl+V), Set NULL / Empty /
  DEFAULT.
- Rows are named by rowid (SQLite), ctid (PostgreSQL) or the primary key, so
  `WITHOUT ROWID` tables and MySQL tables with a key can be edited too.
- Choosing several cells shows their count, and the sum, average, least and
  greatest of the numbers among them. Decimals add exactly; a sum that can't
  be held so starts with `≈`. Masked values aren't read.
- Right-click a cell to filter by its value, or Narrow Results to add a
  condition to the filter there is (=, ≠, >, <, IS NULL, IS NOT NULL).
- Find and replace in the rows loaded (Ctrl+F), and Display As per column (Unix
  time, UUID, text from hex), kept with the layout.
- Copy As CSV / TSV / JSON / JSON Lines / Markdown / HTML / XML / SQL INSERT /
  IN list.
- Export the page or every row to a file, also as an Excel workbook (no
  library needed). Every row is read off the main thread with Stop, up to
  1,000,000. In a workbook, numbers of more than 15 digits stay text so that no
  digit is lost, and values past Excel's 32,767 characters are cut, with a
  warning. Import CSV, TSV, JSON, JSON Lines or an Excel workbook into a table with a
  column mapping, in one transaction.
- Column layout (order, widths, hidden columns) is kept per table.
- Filters can be kept by name per table (the star by the filter bar).
- Copy a table's rows to another saved connection, by column name, in one
  transaction with Stop, making the table there if asked (not from masked columns).
- Foreign keys: key cells show in blue, Open Referenced Row (Ctrl+J) opens the
  target row, and Choose from Referenced Table picks a value from it.
- Freeze columns, sort by several (Shift-click a header), and highlight rules per
  table. Back and forward between tabs (Alt+Left/Right), and preview tabs.
- Filters by regular expression where the engine has them, with the WHERE previewed.
- Generate UUID in a cell, and edit cells from View Row.
- Generate Test Rows writes INSERTs into a query tab.
- Open a data file without a database (Open Data File, or on the command line): its
  rows go into a private in-memory SQLite. Export also writes Parquet.
- Back up and restore: VACUUM INTO, and pg_dump, psql, mysqldump, mysql.
- View Row (Ctrl+I): every column of a row with its whole value, JSON as a tree,
  hex as a dump, and PNG pictures (where a driver gives bytes as hex).
- Related Rows: from a row, the rows its foreign keys point to and the tables
  whose foreign keys point at it.
- Oracle counts only when asked: the pager shows the statistics' estimate
  (`~`) or the rows seen so far (`+`), with a Count button.

**Structure**
- Columns, indexes, foreign keys and the DDL.
- Add, rename, edit and drop columns. SQLite rebuilds the table, keeping its
  rows, indexes and keys; PostgreSQL uses ALTER COLUMN, MySQL one CHANGE COLUMN
  that keeps AUTO_INCREMENT, ON UPDATE, the comment and the character set,
  SQL Server sp_rename and ALTER COLUMN with its default constraint, Oracle
  MODIFY.
- Add and drop indexes, rename tables, and create tables with a dialog.
- Every change is reviewed as SQL before it runs.
- ER diagram: draggable cards, crow's-foot lines, export to SVG.
- Data dictionary: the tables, columns, keys, indexes and comments, and who
  references each table, as one HTML or Markdown file, with a filter by name.
  It runs off the main thread with Stop, and holds no rows.
- Triggers and routines appear in the sidebar.
- A table's menu writes New View, Maintenance (VACUUM, ANALYZE, OPTIMIZE, gather
  statistics...) and Empty the Table into a query tab, so Safe Mode and you see
  them first.
- Build Join: tick a table's foreign keys, in both directions, for a SELECT.
- The Tools menu reads table health per engine: tables without a primary key,
  largest tables, unused or unusable indexes, invalid objects, users and grants. It
  also lists sequences, materialized views, custom types and the slowest statements,
  and writes statements for new schemas, databases, users and grants into a query tab.
- Search Data: which tables hold a value, each opening with the matching rows.
  Masked columns aren't searched. On Oracle a table filter is required, and it
  starts on whole values.
- Column comments show over grid headers, in View Row and in Structure
  (PostgreSQL, MySQL, SQL Server, Oracle).

**Server Dashboard** (PostgreSQL, MySQL, SQL Server, Oracle): sessions, who
blocks whom, a line of server numbers, Refresh and Auto. Cancel Query and End
Session ask first, and aren't offered on Read-Only connections.

**SQL editor**
- Highlighting and find/replace. Completion of keywords, tables and columns
  (aliases resolved), plus snippets (`sel`, `ins`, `upd`, `cte`, `ct`...).
- Format SQL (Shift+Ctrl+F), toggle comment (Ctrl+/), open and save `.sql`
  files (Ctrl+O, Ctrl+S).
- Run the statement at the caret or the selection (Ctrl+Enter), or the whole
  script (Shift+Ctrl+Enter). Statements run off the main thread with Stop,
  each with its own result tab.
- EXPLAIN (QUERY PLAN; EXPLAIN PLAN on Oracle) as a tree, marking steps that read
  a whole table, and saved queries.
- Pin a result so the next run keeps it, and compare two results by a key column
  or whole rows, with no SQL run.
- A result stops at 50,000 rows; Fetch All runs a read again for up to
  1,000,000, which must fit in memory, and the rows there stay if it fails.
- Oracle's DBMS_OUTPUT shows with its statement, also when the statement fails
  (up to 10,000 lines or 256 KB). It goes neither to the history nor to the
  assistant, and masks don't reach it: a mask knows columns, not printed text.
- `:name` parameters: the first run raises a panel of values, the next runs
  with them, written in as escaped literals.
- Open Quickly (Ctrl+P): tables, views, routines and saved queries.
- Multiple cursors: Ctrl+Alt+Up/Down, Ctrl+D for the next match,
  Ctrl+click.
- Vim mode (Preferences): normal, insert, visual and command modes; motions
  with counts, d/y/c operators, `:w`, `:q`, `:run`. Or Emacs keys.
- Syntax color palettes, and most of the app's keys can be changed in Preferences.
- What a server prints shows with its statement: PostgreSQL's notices and SQL
  Server's PRINT, as well as Oracle's DBMS_OUTPUT.
- Saved queries named `Folder/Name` group by folder.

**History**: every statement run, searchable, filtered by connection and
status, exportable as SQL.

**AI assistant** (Anthropic's Claude API, `claude-opus-5-5`; OpenAI's Chat
Completions, `gpt-6-astra`; Ollama on this machine; or any OpenAI-compatible
server. Model and address are in its settings. A server on this machine needs no
consent, since nothing leaves it)
- A chat pane (Ctrl+Alt+A) plus Explain, Optimize, Review, and Fix with AI on a failed
  statement. SQL blocks in replies open in a query tab.
- It asks once per session and provider before sending anything. Questions carry the
  schema (table and column names) and the editor's SQL, never rows.
- Each provider's API key is kept in the credential store.
- `/explain`, `/optimize`, `/review`, `/fix`, `/clear`, `/help`, and `@table` to send a
  table's columns with a question.

**MCP server**: Streamable HTTP on 127.0.0.1, behind a bearer token, read-only.
Tools: `list_connections`, `list_tables`, `describe_table`, `get_table_ddl`,
`list_indexes`, `list_foreign_keys`, `search_schema`, `list_schemas`, `list_routines`,
`explain_query`, `run_query`.
Preferences has a "Copy Client Config" button for Claude Desktop, Cursor and
other clients.

**App**
- A system notification when a query of 5 seconds or more finishes while
  the window is in the background.
- Light, dark or system theme. Preferences for page size, editor font,
  history, bulk-delete confirmation and MCP.
- The last connection and its tabs reopen at launch if it is Read-Only; anything else
  asks first, since reopening logs in. What is open is noted every
  15 seconds, so a crash loses little. Favorites and recent tables in the sidebar;
  pinned tabs, Close Others, and reopening a closed tab (Shift+Ctrl+T).

## Build

```sh
zig build run                                   # needs Zig 0.17.0 and ../myzig
zig build test                                  # 153 tests: drivers against in-process fake servers, SCRAM (RFC 7677), CSV, DDL, MCP over HTTP...
zig build -Doptimize=ReleaseSmall -Dstrip=true  # ~2.5 MB exe on Windows
```

Headless check (no window is shown):

```sh
zig-out/bin/mydatabase --myzig-snapshot=shot.png --myzig-script="click:Open Sample Database;click:customers"
```

## Not yet

Of TablePro's free features (audited against its docs on 2026-11-04):

- Grid: maps of spatial columns (they need map data from the network).
- Editor: code folding.
- Tools: a routine debugger.
- Data: reading Parquet (writing is here).
- Connections: cloud sign-ins (AWS IAM, Cloudflare, Cloud SQL).
- AI: suggestions while typing, which would send SQL all the time, and agent mode,
  which would run statements on its own.
- MCP: tools that write. It only reads, on purpose.
- Extending: plugins. Most of its 37 to 47 engines (its own pages differ; here: 11,
  with MariaDB).

Other limits:

- Oracle: cells stop at 256 KB (CLOB, LONG) or 4 KB (BLOB), and objects and
  BFILEs aren't shown. Editing by ROWID, EXPLAIN PLAN, DBMS_OUTPUT and structure
  edits haven't been run against a real server. EXPLAIN PLAN can't work on a standby,
  which can't write PLAN_TABLE.
- The dashboard's SQL hasn't been run against real servers. MySQL's doesn't
  say who blocks whom.
- Masked values can't be revealed in place: remove the rule and connect again.
- SQL Server: Windows (integrated) logins. Its TLS hasn't met a real server.
- Structure edits on MySQL and SQL Server are tested as the SQL they write, not
  against real servers. ClickHouse's aren't written its way, and fail. Computed
  columns on MySQL are changed with SQL.
- Cassandra tables open as queries (`SELECT ... LIMIT 1000`), not as paged,
  editable grids, since CQL can't page by OFFSET.
- Written and tested only in part, without the real thing at the other end: SSH
  passwords (through ssh's askpass; old OpenSSH may not take them), Parquet files
  (read back by the tests alone), `pg_dump` and `mysqldump` command lines, DBeaver's
  file, tunnel commands, `mydatabase://` registration. See `docs/reference/status.md`.
- Frozen columns show plain values: no rules, display formats or editing in them.
- TLS handshakes are written but haven't been run against a real server yet.
  The PostgreSQL and MySQL drivers are tested against protocol fakes.
