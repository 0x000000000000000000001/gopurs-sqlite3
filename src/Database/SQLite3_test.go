package sqlite3

import (
	"context"
	"database/sql"
	"errors"
	"math"
	"path/filepath"
	"reflect"
	"sync"
	"testing"
	"time"
)

func openTest(t *testing.T, path string) *Database {
	t.Helper()
	db, cleanup, err := OpenImpl(context.Background(), path)
	if err != nil {
		if cleanup != nil {
			cleanup()
		}
		t.Fatal(err)
	}
	t.Cleanup(cleanup)
	return db
}

func execTest(t *testing.T, db *Database, statement string, params ...any) ExecResult {
	t.Helper()
	result, err := ExecuteImpl(context.Background(), db, statement, params)
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func TestValuesParametersAndResults(t *testing.T) {
	db := openTest(t, ":memory:")
	execTest(t, db, "CREATE TABLE cells (id INTEGER PRIMARY KEY, value, empty, real, flag, blob)")
	input := "Robert'); DROP TABLE cells;--"
	result := execTest(t, db, "INSERT INTO cells VALUES (?, ?, ?, ?, ?, ?)", int64(math.MaxInt64), input, nil, 1.25, true, []byte{0, 255})
	if result.Changes != 1 || result.LastInsertRowId != "9223372036854775807" {
		t.Fatal(result)
	}
	rows, err := QueryImpl(context.Background(), db, "SELECT id, value, empty, real, flag, blob FROM cells", nil)
	if err != nil {
		t.Fatal(err)
	}
	want := [][]any{{int64(math.MaxInt64), input, nil, float64(1.25), int64(1), []byte{0, 255}}}
	if !reflect.DeepEqual(rows.Rows, want) {
		t.Fatalf("got %#v, want %#v", rows.Rows, want)
	}
	integerText := func(value any) *string {
		return IntegerTextImpl(func(text string) *string { return &text }, nil, value)
	}
	if got := integerText(rows.Rows[0][0]); got == nil || *got != "9223372036854775807" {
		t.Fatal(got)
	}
	if integerText(1.5) != nil || integerText("12") != nil {
		t.Fatal("non-integers accepted")
	}
	if got := execTest(t, db, "UPDATE cells SET value = ? WHERE id = ?", "none", int64(7)); got.Changes != 0 {
		t.Fatal(got)
	}
	execTest(t, db, "INSERT INTO cells (id) VALUES (1), (2)")
	if got := execTest(t, db, "UPDATE cells SET value = ? WHERE id IN (1, 2)", "both"); got.Changes != 2 {
		t.Fatal(got)
	}
	empty, err := QueryImpl(context.Background(), db, "SELECT id FROM cells WHERE 0", nil)
	if err != nil || len(empty.Rows) != 0 || len(empty.Columns) != 1 {
		t.Fatal(empty, err)
	}
	for _, params := range [][]any{{map[string]any{"x": 1}}, {[]any{1}}, {math.NaN()}, {math.Inf(1)}} {
		if _, err := ExecuteImpl(context.Background(), db, "SELECT ?", params); err == nil {
			t.Fatalf("accepted %#v", params)
		}
	}
	if _, err := QueryImpl(context.Background(), db, "SELECT absent FROM cells", nil); err == nil {
		t.Fatal("missing SQL error")
	}
	execTest(t, db, "DELETE FROM cells")
}

func TestTransactionLifetimeCommitRollbackAndClose(t *testing.T) {
	db := openTest(t, ":memory:")
	execTest(t, db, "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
	acquire, releaseAcquire := context.WithCancel(context.Background())
	tx, cleanup, err := BeginImpl(acquire, db)
	if err != nil {
		t.Fatal(err)
	}
	releaseAcquire() // The EffectFnAff bridge does this immediately after delivery.
	if _, err := ExecuteTransactionImpl(context.Background(), tx, "INSERT INTO items VALUES (?, ?)", []any{int64(1), "committed"}); err != nil {
		t.Fatal(err)
	}
	if err := CommitImpl(context.Background(), tx); err != nil {
		t.Fatal(err)
	}
	cleanup()
	if _, err := QueryTransactionImpl(context.Background(), tx, "SELECT 1", nil); !errors.Is(err, sql.ErrTxDone) {
		t.Fatal(err)
	}
	second, secondCleanup, err := BeginImpl(context.Background(), db)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ExecuteTransactionImpl(context.Background(), second, "INSERT INTO items VALUES (2, 'rollback')", nil); err != nil {
		t.Fatal(err)
	}
	secondCleanup()
	rows, err := QueryImpl(context.Background(), db, "SELECT name FROM items", nil)
	if err != nil || len(rows.Rows) != 1 || rows.Rows[0][0] != "committed" {
		t.Fatal(rows, err)
	}
	active, _, err := BeginImpl(context.Background(), db)
	if err != nil {
		t.Fatal(err)
	}
	if err := CloseImpl(db); err != nil {
		t.Fatal(err)
	}
	if !active.done {
		t.Fatal("close left a transaction active")
	}
	if err := CloseImpl(db); err != nil {
		t.Fatal(err)
	}
	if _, err := QueryImpl(context.Background(), db, "SELECT 1", nil); err == nil {
		t.Fatal("closed database accepted query")
	}
}

func TestCancellationAndCleanup(t *testing.T) {
	db := openTest(t, ":memory:")
	execTest(t, db, "CREATE TABLE retained (value TEXT)")
	execTest(t, db, "INSERT INTO retained VALUES ('survives interruption')")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, cleanup, err := OpenImpl(ctx, ":memory:"); err == nil {
		if cleanup != nil {
			cleanup()
		}
		t.Fatal("canceled open succeeded")
	} else if cleanup != nil {
		cleanup()
	}
	tx, cleanup, err := BeginImpl(context.Background(), db)
	if err != nil {
		t.Fatal(err)
	}
	wait, stop := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer stop()
	if _, _, err := BeginImpl(wait, db); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal(err)
	}
	cleanup()
	if !tx.done {
		t.Fatal("acquisition cleanup did not roll back")
	}
	queryCtx, stopQuery := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer stopQuery()
	_, err = QueryImpl(queryCtx, db, "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n", nil)
	if err == nil || queryCtx.Err() == nil {
		t.Fatal("query did not observe cancellation", err)
	}
	if result, err := QueryImpl(context.Background(), db, "SELECT value FROM retained", nil); err != nil || len(result.Rows) != 1 || result.Rows[0][0] != "survives interruption" {
		t.Fatal("memory database lost after interrupted connection", result, err)
	}
}

func TestPersistenceAndConcurrentClose(t *testing.T) {
	path := filepath.Join(t.TempDir(), "items.sqlite")
	db := openTest(t, path)
	execTest(t, db, "CREATE TABLE items (value TEXT)")
	execTest(t, db, "INSERT INTO items VALUES (?)", "saved")
	if err := CloseImpl(db); err != nil {
		t.Fatal(err)
	}
	reopened := openTest(t, path)
	rows, err := QueryImpl(context.Background(), reopened, "SELECT value FROM items", nil)
	if err != nil || rows.Rows[0][0] != "saved" {
		t.Fatal(rows, err)
	}
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, _ = QueryImpl(context.Background(), reopened, "SELECT value FROM items", nil)
			_ = CloseImpl(reopened)
		}()
	}
	wg.Wait()
}

func TestIndependentMemoryAndFailedCommit(t *testing.T) {
	first := openTest(t, ":memory:")
	second := openTest(t, ":memory:")
	execTest(t, first, "CREATE TABLE private (value TEXT)")
	if _, err := QueryImpl(context.Background(), second, "SELECT * FROM private", nil); err == nil {
		t.Fatal("independent :memory: databases shared their schema")
	}
	execTest(t, first, "PRAGMA foreign_keys = ON")
	execTest(t, first, "CREATE TABLE parent (id INTEGER PRIMARY KEY)")
	execTest(t, first, "CREATE TABLE child (parent_id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)")
	tx, _, err := BeginImpl(context.Background(), first)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ExecuteTransactionImpl(context.Background(), tx, "INSERT INTO child VALUES (99)", nil); err != nil {
		t.Fatal(err)
	}
	if err := CommitImpl(context.Background(), tx); err == nil {
		t.Fatal("deferred foreign-key violation committed")
	}
	children, err := QueryImpl(context.Background(), first, "SELECT parent_id FROM child", nil)
	if err != nil || len(children.Rows) != 0 {
		t.Fatal("failed commit retained writes", children, err)
	}
}
