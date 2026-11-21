# gopurs-sqlite3

SQLite for PureScript applications compiled by gopurs. Operations return `Aff`,
use native Go database handles and propagate Go errors through the FFI bridge.
The implementation uses `database/sql` with the pure Go `modernc.org/sqlite`
driver; no C compiler or separately installed SQLite library is required.

The [Task list API example](../gopurs/examples/task-list-api/README.md) combines this port with
PureScript routing and JSON decoding, a native HTTP transport, and a persistence
test against the compiled executable.

## Use

Add the local package as `sqlite3`, and retain the Go overrides for its transitive
dependencies (including `aff` and `foreign`). This checkout's
`spago.yaml` is a complete development configuration. See gopurs's
[library development guide](../gopurs/docs/development.md#configuration-and-lockfiles)
for how overrides propagate to an application.

```purescript
import Prelude
import Data.Array as Array
import Database.SQLite3 as SQL
import Effect (Effect)
import Effect.Aff (launchAff_)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Foreign (unsafeToForeign)

main :: Effect Unit
main = launchAff_ $ SQL.withDatabase "tasks.sqlite" \db -> do
  void $ SQL.execute db
    "CREATE TABLE IF NOT EXISTS tasks (id INTEGER PRIMARY KEY, title TEXT NOT NULL)" []
  inserted <- SQL.execute db "INSERT INTO tasks (title) VALUES (?)"
    [unsafeToForeign "Write a typed FFI"]
  liftEffect $ log inserted.lastInsertRowId
  result <- SQL.query db "SELECT CAST(id AS TEXT), title FROM tasks ORDER BY id" []
  liftEffect $ log ("Rows: " <> show (Array.length result.rows))
```

After the typed frontend build, install the Go dependency pins before running
the backend. Include every resolved local Go port in the dependency command;
for the sibling checkout layout used here:

```sh
spago build
node ../gopurs/tools/library-go-dependencies.mjs output ../gopurs-*
node ../gopurs/bin/gopurs.js --main Main
(cd output && go build -mod=readonly -o app ./main)
```

The helper reads `go-dependencies.json` without replacing application-managed
`go.mod` or `go.sum`. Commit those generated module files when distributing an
application. SQLite is pinned to `modernc.org/sqlite v1.34.5` and its matching
`modernc.org/libc v1.55.3`; the native tests also use `go.mod` and `go.sum` in this
checkout. The pinned driver declares Go 1.21, while this port declares Go 1.22.
Its upstream platform list includes gopurs's Linux amd64/arm64 and macOS arm64
targets. Native execution is qualified on the host running the tests; cross
compilation alone does not qualify execution on another platform.

## SQL values

`execute` and `query` accept positional `Array Foreign` parameters. Construct
ordinary values with `Foreign.unsafeToForeign` and use placeholders rather than
interpolating values into SQL. The boundary accepts only SQL NULL, booleans,
strings, signed native integers, finite numbers and native byte slices. Arrays,
records, functions, NaN and infinities are rejected before executing SQL.

- `SQL.null` represents SQL NULL. An empty string, zero and false remain values.
- `SQL.integer64 decimal` parses a signed 64-bit integer into `Maybe Foreign`;
  overflow and invalid text return `Nothing`, without passing through a float.
- Query results contain `columns :: Array String` and `rows :: Array (Array Foreign)`.
  Both preserve column order, including repeated names. No rows means `[]`.
- Use `Foreign.readString` and `Foreign.readNumber` for TEXT and REAL, and
  `Foreign.isNull` for NULL. `Foreign.readInt` is appropriate for integers known
  to fit PureScript's range. Use `SQL.integerText` for lossless SQLite INTEGER
  decoding, including values outside PureScript Int and JavaScript's exact range.
- BLOB results are owned native byte slices, copied before the SQL row advances.
  They can be passed back as parameters. They are opaque to PureScript;
  a separate typed buffer FFI is needed to inspect their bytes.

`execute` returns the driver's real affected-row count and last insert rowid
from the same execution result. Rowids are decimal strings. The rowid field is
meaningful for rowid-producing INSERT statements; updates, deletes and DDL may
retain a previous rowid. The affected-row count must fit PureScript Int, otherwise
an error is returned after execution. For compound SQL, these result fields
describe the driver's final statement; prefer one statement per operation.

## Resource and transaction lifetime

`withDatabase path use` closes the database on success, error or cancellation.
`open`/`close` are available for longer-lived owners. `close` is idempotent and
rolls back active transactions before closing the pool. All query rows are
materialized and closed before returning; this API is not a streaming cursor.

The pool has one operational connection. `:memory:` uses a unique private
shared-memory URI plus an idle anchor connection: data survives replacement of
an operational connection invalidated by cancellation. File databases need no
anchor. A transaction reserves the operational connection. Inside `withTransaction`,
use `executeTransaction` and `queryTransaction`; using database-level operations
there would wait for the connection that the transaction already owns. Connection
pragmas may need reapplying if cancellation forces a new physical connection;
use driver DSN `_pragma` options for settings required on every connection. Nested
transactions/savepoints and configurable pools are outside this API.

```purescript
SQL.withTransaction db \tx -> do
  void $ SQL.executeTransaction tx "UPDATE accounts SET balance = balance - ? WHERE id = ?"
    [unsafeToForeign 10, unsafeToForeign 1]
  void $ SQL.executeTransaction tx "UPDATE accounts SET balance = balance + ? WHERE id = ?"
    [unsafeToForeign 10, unsafeToForeign 2]
```

`withTransaction` commits after success and rolls back after failure or
cancellation. `begin`/`commit`/`rollback` support explicit lifetime management;
rollback is idempotent, including after commit. Operations after completion
fail. A transaction owns a separate context: the bridge ending the `begin`
operation does not end the transaction. Abandoned acquisitions supply cleanup
to the bridge so late results cannot leak a connection.

Queries and executions receive the operation context. Canceling an Aff cancels
the driver operation; it does not undo already committed statements. A transaction
is the unit for rollback. Commit is a finalization operation and cannot promise
to undo a commit that already won a cancellation race. Keep acquisition and
release inside the provided bracket helpers when cancellation matters.

## Validation

From the development checkout, with the typed compiler and the gopurs JavaScript
bundle available:

```sh
./bin/test
```

The runner snapshots local library sources into a temporary workspace, runs
native Go tests under `-race`, then builds and executes real PureScript in release
and dev modes. Set `GOPURS_ROOT` for another compiler checkout, `GOPURS_PURS` for
the typed frontend, or `GOPURS_TEST_KEEP_WORKSPACE=1` to retain successful logs.
Failed workspaces are retained. Dependency packages must be in the Spago cache
for its offline frontend build.

Native tests cover values, parameter rejection, row counts, 64-bit IDs,
transaction lifetime, cancellation, resource cleanup, file persistence and
concurrent closure. PureScript integration checks the generated adapters,
decoding, commit/rollback and cancellation. The JavaScript foreign module
deliberately rejects execution: this is a native Go package.

The transaction and parameter scenarios were informed by
[`i-am-the-slime/go-ffi`](https://github.com/i-am-the-slime/go-ffi), with a new
implementation using gopurs's typed FFI contracts. Driver documentation and
license: [modernc.org/sqlite](https://pkg.go.dev/modernc.org/sqlite).
