# gopurs-sqlite3

SQLite for gopurs, with `Aff` operations and the pure Go `modernc.org/sqlite`
driver. No C compiler or separate SQLite installation is needed.

For a complete application, see the [Task list API example](../gopurs/examples/task-list-api/README.md).

## Use

Add the local package as `sqlite3`, and retain the Go overrides for its transitive
dependencies (including `aff` and `foreign`). This checkout's `spago.yaml` is a
complete development configuration. See the
[local Go development guide](../gopurs/README.md#develop-one-library-locally)
for toolchain setup, sibling dependencies, and Go commands.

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
    [ unsafeToForeign "Write a typed FFI" ]
  liftEffect $ log inserted.lastInsertRowId
  result <- SQL.query db "SELECT CAST(id AS TEXT), title FROM tasks ORDER BY id" []
  liftEffect $ log ("Rows: " <> show (Array.length result.rows))
```

Compile and build an application directly with `gopurs` (which discovers
`go-dependencies.json` automatically):

```sh
spago fetch
gopurs --main Main -o app
./app
```

<details>
<summary>Driver versions and platform qualification</summary>

SQLite is pinned in `go-dependencies.json` to `modernc.org/sqlite v1.34.5` and
its matching `modernc.org/libc v1.55.3`; the native Go tests also use `go.mod`
and `go.sum` in this checkout. The pinned driver declares Go 1.21, while this
port declares Go 1.22. Its upstream platform list includes gopurs's Linux
amd64/arm64 and macOS arm64 targets. Native execution is qualified on the host
running the tests; cross compilation alone does not qualify execution on another
platform.

</details>

## SQL values

`execute` and `query` accept positional `Array Foreign` parameters. Construct
ordinary values with `Foreign.unsafeToForeign` and use placeholders rather than
interpolating values into SQL. The boundary accepts only SQL NULL, booleans,
strings, signed native integers, finite numbers, and native byte slices. Arrays,
records, functions, NaN, and infinities are rejected before executing SQL.

- `SQL.null` represents SQL NULL. An empty string, zero, and false remain values.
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
meaningful for rowid-producing INSERT statements; updates, deletes, and DDL may
retain a previous rowid. The affected-row count must fit PureScript Int, otherwise
an error is returned after execution. For compound SQL, these result fields
describe the driver's final statement; prefer one statement per operation.

## Resource and transaction lifetime

`withDatabase path use` closes the database on success, error, or cancellation.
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
    [ unsafeToForeign 10, unsafeToForeign 1 ]
  void $ SQL.executeTransaction tx "UPDATE accounts SET balance = balance + ? WHERE id = ?"
    [ unsafeToForeign 10, unsafeToForeign 2 ]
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

Run both the native Go race tests (`./src/Database`) and the PureScript
integration suite (`Test.Main`) in release and dev profiles:

```sh
./bin/test
./bin/test --dev
```

Native tests cover values, parameter rejection, row counts, 64-bit IDs,
transaction lifetime, cancellation, resource cleanup, file persistence, and
concurrent closure. PureScript integration checks the generated adapters,
decoding, BLOB round-trips, explicit and bracketed transactions, rollback,
cancellation, independent `:memory:` isolation, and file persistence. The
JavaScript foreign module deliberately rejects execution: this is a native Go
package.

Driver documentation and license: [modernc.org/sqlite](https://pkg.go.dev/modernc.org/sqlite).
