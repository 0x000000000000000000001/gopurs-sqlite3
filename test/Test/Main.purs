module Test.Main where

import Prelude

import Control.Monad.Except (runExcept)
import Data.Array (index, length)
import Data.Either (Either(..), either, isLeft)
import Data.Maybe (Maybe(..))
import Data.Number (infinity, nan)
import Data.Time.Duration (Milliseconds(..))
import Database.SQLite3 as SQL
import Effect (Effect)
import Effect.Aff (Aff, attempt, bracket, delay, error, forkAff, killFiber, message, never, runAff_, throwError)
import Effect.Aff.AVar as AVar
import Effect.Class (liftEffect)
import Effect.Console (log)
import Foreign (Foreign, isNull, readInt, readNumber, readString, unsafeToForeign)
import Test.Assert (assert, assert', assertEqual)

foreign import mkTempDir :: Effect String
foreign import removeAll :: String -> Effect Unit

cell :: Int -> Int -> SQL.QueryResult -> Maybe Foreign
cell row column result = index result.rows row >>= flip index column

expectInt :: Int -> Int -> Int -> SQL.QueryResult -> Effect Unit
expectInt row col expected result =
  case cell row col result of
    Nothing -> assert' "expected Int cell, got Nothing" false
    Just value -> case runExcept (readInt value) of
      Left _ -> assert' "expected Int cell, decode failed" false
      Right actual -> assertEqual { expected, actual }

expectString :: Int -> Int -> String -> SQL.QueryResult -> Effect Unit
expectString row col expected result =
  case cell row col result of
    Nothing -> assert' "expected String cell, got Nothing" false
    Just value -> case runExcept (readString value) of
      Left _ -> assert' "expected String cell, decode failed" false
      Right actual -> assertEqual { expected, actual }

expectNumber :: Int -> Int -> Number -> SQL.QueryResult -> Effect Unit
expectNumber row col expected result =
  case cell row col result of
    Nothing -> assert' "expected Number cell, got Nothing" false
    Just value -> case runExcept (readNumber value) of
      Left _ -> assert' "expected Number cell, decode failed" false
      Right actual -> assertEqual { expected, actual }

expectNull :: Int -> Int -> SQL.QueryResult -> Effect Unit
expectNull row col result =
  case cell row col result of
    Nothing -> assert' "expected NULL cell, got Nothing" false
    Just value -> assert' "expected SQL NULL" (isNull value)

main :: Effect Unit
main =
  runAff_
    (either (\err -> assert' ("SQLite integration FAILED: " <> message err) false) (const (pure unit)))
    suite

suite :: Aff Unit
suite = do
  testCrudAndTypes
  testDuplicateColumnsAndInt64
  testTransactionsAndRollback
  testErrorsAndCancellation
  testExplicitOpenCloseAndTransactions
  testIndependentMemoryDatabases
  testFileDatabasePersistence
  liftEffect $ log "SQLite PureScript integration passed"

testCrudAndTypes :: Aff Unit
testCrudAndTypes =
  SQL.withDatabase ":memory:" \db -> do
    void $ SQL.execute db "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT, note, amount REAL, flag INTEGER, raw BLOB)" []
    blobSeed <- SQL.query db "SELECT X'000102FF' AS raw" []
    rawBlob <- case cell 0 0 blobSeed of
      Nothing -> throwError (error "missing BLOB seed cell")
      Just b -> pure b

    inserted <- SQL.execute db "INSERT INTO items VALUES (?, ?, ?, ?, ?, ?)"
      [ unsafeToForeign 1
      , unsafeToForeign "hello ' SQL"
      , SQL.null
      , unsafeToForeign 1.25
      , unsafeToForeign true
      , rawBlob
      ]
    liftEffect $ assertEqual { expected: 1, actual: inserted.changes }
    liftEffect $ assertEqual { expected: "1", actual: inserted.lastInsertRowId }

    rows <- SQL.query db "SELECT id, title, note, amount, flag, hex(raw), length(raw) FROM items" []
    liftEffect do
      assertEqual { expected: [ "id", "title", "note", "amount", "flag", "hex(raw)", "length(raw)" ], actual: rows.columns }
      expectInt 0 0 1 rows
      expectString 0 1 "hello ' SQL" rows
      expectNull 0 2 rows
      expectNumber 0 3 1.25 rows
      expectInt 0 4 1 rows
      expectString 0 5 "000102FF" rows
      expectInt 0 6 4 rows

    void $ SQL.execute db "INSERT INTO items (id, title, flag) VALUES (?, ?, ?)"
      [ unsafeToForeign 10, unsafeToForeign "false-flag", unsafeToForeign false ]
    flagRow <- SQL.query db "SELECT flag FROM items WHERE id = ?" [ unsafeToForeign 10 ]
    liftEffect $ expectInt 0 0 0 flagRow

    deleted <- SQL.execute db "DELETE FROM items WHERE id = ?" [ unsafeToForeign 10 ]
    liftEffect $ assertEqual { expected: 1, actual: deleted.changes }
    changed <- SQL.execute db "UPDATE items SET title = ? WHERE id = ?" [ unsafeToForeign "absent", unsafeToForeign 9 ]
    liftEffect $ assertEqual { expected: 0, actual: changed.changes }

    empty <- SQL.query db "SELECT id FROM items WHERE 0" []
    liftEffect do
      assertEqual { expected: [ "id" ], actual: empty.columns }
      assertEqual { expected: 0, actual: length empty.rows }

testDuplicateColumnsAndInt64 :: Aff Unit
testDuplicateColumnsAndInt64 =
  SQL.withDatabase ":memory:" \db -> do
    dupCols <- SQL.query db "SELECT 10 AS x, 20 AS x" []
    liftEffect do
      assertEqual { expected: [ "x", "x" ], actual: dupCols.columns }
      expectInt 0 0 10 dupCols
      expectInt 0 1 20 dupCols

    big <- SQL.query db "SELECT 9223372036854775807 AS value" []
    liftEffect $ assertEqual { expected: Just "9223372036854775807", actual: cell 0 0 big >>= SQL.integerText }
    liftEffect do
      assertEqual { expected: Nothing, actual: SQL.integerText (unsafeToForeign "12") }
      assertEqual { expected: Nothing, actual: SQL.integerText (unsafeToForeign 1.5) }
      assertEqual { expected: Nothing, actual: SQL.integerText SQL.null }
      assertEqual { expected: true, actual: isNothing (SQL.integer64 "9223372036854775808") }
      assertEqual { expected: true, actual: isNothing (SQL.integer64 "not-an-int") }
    case SQL.integer64 "-9223372036854775808" of
      Nothing -> throwError (error "int64 parameter rejected")
      Just value -> do
        roundtrip <- SQL.query db "SELECT ? AS value" [ value ]
        liftEffect $ assertEqual { expected: Just "-9223372036854775808", actual: cell 0 0 roundtrip >>= SQL.integerText }
  where
  isNothing Nothing = true
  isNothing (Just _) = false

testTransactionsAndRollback :: Aff Unit
testTransactionsAndRollback =
  SQL.withDatabase ":memory:" \db -> do
    void $ SQL.execute db "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT, amount REAL)" []
    void $ SQL.execute db "INSERT INTO items VALUES (1, 'initial', 1.0)" []

    SQL.withTransaction db \tx -> do
      delay (Milliseconds 1.0)
      void $ SQL.executeTransaction tx "INSERT INTO items VALUES (2, 'committed', 2.0)" []
      inside <- SQL.queryTransaction tx "SELECT id FROM items" []
      liftEffect $ assertEqual { expected: 2, actual: length inside.rows }

    failed <- attempt $ SQL.withTransaction db \tx -> do
      void $ SQL.executeTransaction tx "INSERT INTO items VALUES (3, 'rolled back', 3.0)" []
      throwError (error "rollback test")
    liftEffect $ assert (isLeft failed)
    after <- SQL.query db "SELECT id FROM items ORDER BY id" []
    liftEffect $ assertEqual { expected: 2, actual: length after.rows }

    ready <- AVar.empty
    transactionFiber <- forkAff $ SQL.withTransaction db \tx -> do
      void $ SQL.executeTransaction tx "INSERT INTO items VALUES (4, 'canceled', 4.0)" []
      AVar.put unit ready
      never
    AVar.take ready
    killFiber (error "cancel transaction") transactionFiber
    afterCancel <- SQL.query db "SELECT id FROM items ORDER BY id" []
    liftEffect $ assertEqual { expected: 2, actual: length afterCancel.rows }

    void $ SQL.execute db "PRAGMA foreign_keys = ON" []
    void $ SQL.execute db "CREATE TABLE parent (id INTEGER PRIMARY KEY)" []
    void $ SQL.execute db "CREATE TABLE child (parent_id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)" []
    commitFailure <- attempt $ SQL.withTransaction db \tx ->
      void $ SQL.executeTransaction tx "INSERT INTO child VALUES (99)" []
    liftEffect $ assert (isLeft commitFailure)
    children <- SQL.query db "SELECT parent_id FROM child" []
    liftEffect $ assertEqual { expected: 0, actual: length children.rows }

testErrorsAndCancellation :: Aff Unit
testErrorsAndCancellation =
  SQL.withDatabase ":memory:" \db -> do
    void $ SQL.execute db "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT)" []
    void $ SQL.execute db "INSERT INTO items VALUES (1, 'one'), (2, 'two')" []

    invalid <- attempt $ SQL.query db "SELECT missing FROM items" []
    liftEffect $ assert (isLeft invalid)
    invalidParameter <- attempt $ SQL.execute db "SELECT ?" [ unsafeToForeign { bad: true } ]
    liftEffect $ assert (isLeft invalidParameter)
    nanParameter <- attempt $ SQL.execute db "SELECT ?" [ unsafeToForeign nan ]
    liftEffect $ assert (isLeft nanParameter)
    infParameter <- attempt $ SQL.execute db "SELECT ?" [ unsafeToForeign infinity ]
    liftEffect $ assert (isLeft infParameter)

    fiber <- forkAff $ void $ SQL.query db
      "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n" []
    delay (Milliseconds 20.0)
    killFiber (error "cancel SQL") fiber
    alive <- SQL.query db "SELECT id FROM items" []
    liftEffect $ assertEqual { expected: 2, actual: length alive.rows }

testExplicitOpenCloseAndTransactions :: Aff Unit
testExplicitOpenCloseAndTransactions = do
  db <- SQL.open ":memory:"
  void $ SQL.execute db "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)" []

  tx1 <- SQL.begin db
  void $ SQL.executeTransaction tx1 "INSERT INTO kv VALUES (?, ?)" [ unsafeToForeign "a", unsafeToForeign "1" ]
  SQL.commit tx1
  SQL.rollback tx1
  afterDone <- attempt $ SQL.queryTransaction tx1 "SELECT * FROM kv" []
  liftEffect $ assert (isLeft afterDone)

  tx2 <- SQL.begin db
  void $ SQL.executeTransaction tx2 "INSERT INTO kv VALUES (?, ?)" [ unsafeToForeign "b", unsafeToForeign "2" ]
  SQL.rollback tx2
  SQL.rollback tx2

  res <- SQL.query db "SELECT k, v FROM kv ORDER BY k" []
  liftEffect do
    assertEqual { expected: 1, actual: length res.rows }
    expectString 0 0 "a" res
    expectString 0 1 "1" res

  SQL.close db
  SQL.close db
  closedQuery <- attempt $ SQL.query db "SELECT 1" []
  liftEffect $ assert (isLeft closedQuery)

testIndependentMemoryDatabases :: Aff Unit
testIndependentMemoryDatabases =
  SQL.withDatabase ":memory:" \db1 ->
    SQL.withDatabase ":memory:" \db2 -> do
      void $ SQL.execute db1 "CREATE TABLE only_in_one (x INTEGER)" []
      missingInTwo <- attempt $ SQL.query db2 "SELECT x FROM only_in_one" []
      liftEffect $ assert (isLeft missingInTwo)

testFileDatabasePersistence :: Aff Unit
testFileDatabasePersistence =
  bracket (liftEffect mkTempDir) (liftEffect <<< removeAll) \dir -> do
    let dbPath = dir <> "/persisted.sqlite"
    SQL.withDatabase dbPath \db -> do
      void $ SQL.execute db "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)" []
      SQL.withTransaction db \tx -> do
        void $ SQL.executeTransaction tx "INSERT INTO notes (body) VALUES (?)" [ unsafeToForeign "first" ]
        void $ SQL.executeTransaction tx "INSERT INTO notes (body) VALUES (?)" [ unsafeToForeign "second" ]
    SQL.withDatabase dbPath \reopened -> do
      res <- SQL.query reopened "SELECT id, body FROM notes ORDER BY id" []
      liftEffect do
        assertEqual { expected: 2, actual: length res.rows }
        expectString 0 1 "first" res
        expectString 1 1 "second" res
