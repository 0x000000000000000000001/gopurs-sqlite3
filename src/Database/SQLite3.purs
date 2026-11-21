-- | SQLite on the native Go backend, with an explicit Foreign cell boundary.
module Database.SQLite3
  ( Database, Transaction, ExecResult, QueryResult
  , open, close, execute, query, begin, commit, rollback
  , executeTransaction, queryTransaction, withDatabase, withTransaction
  , null, integer64, integerText
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Effect.Aff (Aff, bracket)
import Effect.Aff.Compat (EffectFnAff, fromEffectFnAff)
import Foreign (Foreign)

foreign import data Database :: Type
foreign import data Transaction :: Type

-- | Decimal text preserves all signed 64-bit SQLite rowids. The rowid is
-- | meaningful only for INSERT statements that create a rowid.
type ExecResult = { changes :: Int, lastInsertRowId :: String }

-- | Columns and cells retain SQLite order, including duplicate column names.
type QueryResult = { columns :: Array String, rows :: Array (Array Foreign) }

foreign import openImpl :: String -> EffectFnAff Database
foreign import closeImpl :: Database -> EffectFnAff Unit
foreign import executeImpl :: Database -> String -> Array Foreign -> EffectFnAff ExecResult
foreign import queryImpl :: Database -> String -> Array Foreign -> EffectFnAff QueryResult
foreign import beginImpl :: Database -> EffectFnAff Transaction
foreign import commitImpl :: Transaction -> EffectFnAff Unit
foreign import rollbackImpl :: Transaction -> EffectFnAff Unit
foreign import executeTransactionImpl :: Transaction -> String -> Array Foreign -> EffectFnAff ExecResult
foreign import queryTransactionImpl :: Transaction -> String -> Array Foreign -> EffectFnAff QueryResult
foreign import null :: Foreign
foreign import integerTextImpl :: forall r. (String -> r) -> r -> Foreign -> r
foreign import integer64Impl :: forall r. (Foreign -> r) -> r -> String -> r

open :: String -> Aff Database
open = fromEffectFnAff <<< openImpl

close :: Database -> Aff Unit
close = fromEffectFnAff <<< closeImpl

execute :: Database -> String -> Array Foreign -> Aff ExecResult
execute db sql params = fromEffectFnAff (executeImpl db sql params)

query :: Database -> String -> Array Foreign -> Aff QueryResult
query db sql params = fromEffectFnAff (queryImpl db sql params)

begin :: Database -> Aff Transaction
begin = fromEffectFnAff <<< beginImpl

commit :: Transaction -> Aff Unit
commit = fromEffectFnAff <<< commitImpl

-- | Idempotent; safe as a finalizer after a successful commit.
rollback :: Transaction -> Aff Unit
rollback = fromEffectFnAff <<< rollbackImpl

executeTransaction :: Transaction -> String -> Array Foreign -> Aff ExecResult
executeTransaction tx sql params = fromEffectFnAff (executeTransactionImpl tx sql params)

queryTransaction :: Transaction -> String -> Array Foreign -> Aff QueryResult
queryTransaction tx sql params = fromEffectFnAff (queryTransactionImpl tx sql params)

withDatabase :: forall a. String -> (Database -> Aff a) -> Aff a
withDatabase path = bracket (open path) close

-- | Commit after successful use; roll back on errors and cancellation.
-- | The callback must use transaction operations, since it owns the sole connection.
withTransaction :: forall a. Database -> (Transaction -> Aff a) -> Aff a
withTransaction db use = bracket (begin db) rollback \tx -> do
  result <- use tx
  commit tx
  pure result

-- | Lossless decimal text for a native SQLite integer cell; Nothing otherwise.
integerText :: Foreign -> Maybe String
integerText = integerTextImpl Just Nothing

-- | Parse a signed 64-bit decimal integer without rounding through Number.
integer64 :: String -> Maybe Foreign
integer64 = integer64Impl Just Nothing
