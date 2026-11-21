module Test.Main where

import Prelude

import Control.Monad.Except (runExcept)
import Data.Array (index, length)
import Data.Either (Either(..), isLeft)
import Data.Maybe (Maybe(..))
import Database.SQLite3 as SQL
import Effect (Effect)
import Effect.Aff (Aff, attempt, catchError, delay, error, forkAff, killFiber, launchAff_, message, never, throwError)
import Effect.Aff.AVar as AVar
import Effect.Class (liftEffect)
import Effect.Console (log)
import Data.Time.Duration (Milliseconds(..))
import Foreign (Foreign, isNull, readInt, readNumber, readString, unsafeToForeign)
import Test.Assert (assert, assertEqual)

cell :: Int -> Int -> SQL.QueryResult -> Maybe Foreign
cell row column result = index result.rows row >>= flip index column

main :: Effect Unit
main = launchAff_ $ catchError suite \err -> liftEffect $ log ("SQLite integration FAILED: " <> message err)

suite :: Aff Unit
suite = do
  SQL.withDatabase ":memory:" \db -> do
    void $ SQL.execute db "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT, note, amount REAL)" []
    inserted <- SQL.execute db "INSERT INTO items VALUES (?, ?, ?, ?)"
      [ unsafeToForeign 1, unsafeToForeign "hello ' SQL", SQL.null, unsafeToForeign 1.25 ]
    liftEffect $ assertEqual { expected: 1, actual: inserted.changes }
    liftEffect $ assertEqual { expected: "1", actual: inserted.lastInsertRowId }
    rows <- SQL.query db "SELECT id, title, note, amount FROM items" []
    liftEffect do
      assertEqual { expected: ["id", "title", "note", "amount"], actual: rows.columns }
      assertEqual { expected: Just (Right 1), actual: (runExcept <<< readInt) <$> cell 0 0 rows }
      assertEqual { expected: Just (Right "hello ' SQL"), actual: (runExcept <<< readString) <$> cell 0 1 rows }
      assertEqual { expected: Just true, actual: isNull <$> cell 0 2 rows }
      assertEqual { expected: Just (Right 1.25), actual: (runExcept <<< readNumber) <$> cell 0 3 rows }
    big <- SQL.query db "SELECT 9223372036854775807 AS value" []
    liftEffect $ assertEqual { expected: Just "9223372036854775807", actual: cell 0 0 big >>= SQL.integerText }
    case SQL.integer64 "-9223372036854775808" of
      Nothing -> throwError (error "int64 parameter rejected")
      Just value -> do
        roundtrip <- SQL.query db "SELECT ? AS value" [value]
        liftEffect $ assertEqual { expected: Just "-9223372036854775808", actual: cell 0 0 roundtrip >>= SQL.integerText }
    changed <- SQL.execute db "UPDATE items SET title = ? WHERE id = ?" [unsafeToForeign "absent", unsafeToForeign 9]
    liftEffect $ assertEqual { expected: 0, actual: changed.changes }
    SQL.withTransaction db \tx -> do
      delay (Milliseconds 1.0)
      void $ SQL.executeTransaction tx "INSERT INTO items VALUES (2, 'committed', NULL, 2.0)" []
      inside <- SQL.queryTransaction tx "SELECT id FROM items" []
      liftEffect $ assertEqual { expected: 2, actual: length inside.rows }
    failed <- attempt $ SQL.withTransaction db \tx -> do
      void $ SQL.executeTransaction tx "INSERT INTO items VALUES (3, 'rolled back', NULL, 3.0)" []
      throwError (error "rollback test")
    liftEffect $ assert (isLeft failed)
    after <- SQL.query db "SELECT id FROM items ORDER BY id" []
    liftEffect $ assertEqual { expected: 2, actual: length after.rows }
    ready <- AVar.empty
    transactionFiber <- forkAff $ SQL.withTransaction db \tx -> do
      void $ SQL.executeTransaction tx "INSERT INTO items VALUES (4, 'canceled', NULL, 4.0)" []
      AVar.put unit ready
      never
    AVar.take ready
    killFiber (error "cancel transaction") transactionFiber
    afterCancel <- SQL.query db "SELECT id FROM items ORDER BY id" []
    liftEffect $ assertEqual { expected: 2, actual: length afterCancel.rows }
    invalid <- attempt $ SQL.query db "SELECT missing FROM items" []
    liftEffect $ assert (isLeft invalid)
    invalidParameter <- attempt $ SQL.execute db "SELECT ?" [unsafeToForeign { bad: true }]
    liftEffect $ assert (isLeft invalidParameter)
    void $ SQL.execute db "PRAGMA foreign_keys = ON" []
    void $ SQL.execute db "CREATE TABLE parent (id INTEGER PRIMARY KEY)" []
    void $ SQL.execute db "CREATE TABLE child (parent_id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)" []
    commitFailure <- attempt $ SQL.withTransaction db \tx ->
      void $ SQL.executeTransaction tx "INSERT INTO child VALUES (99)" []
    liftEffect $ assert (isLeft commitFailure)
    children <- SQL.query db "SELECT parent_id FROM child" []
    liftEffect $ assertEqual { expected: 0, actual: length children.rows }
    empty <- SQL.query db "SELECT id FROM items WHERE 0" []
    liftEffect $ assertEqual { expected: 0, actual: length empty.rows }
    fiber <- forkAff $ void $ SQL.query db
      "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n" []
    delay (Milliseconds 20.0)
    killFiber (error "cancel SQL") fiber
    alive <- SQL.query db "SELECT id FROM items" []
    liftEffect $ assertEqual { expected: 2, actual: length alive.rows }
  liftEffect $ log "SQLite PureScript integration passed"
