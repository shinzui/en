module StoreSpan (CompletedRead (..), ReadOutcome (..), StorePublisher (..), StoreReadName (..), storeReadName) where

import Data.Text (Text)
import OpenTelemetry.Trace.Core (SpanContext, Timestamp)

data StoreReadName = Probe | ReadRelation | ReadReverse

storeReadName :: StoreReadName -> Text
storeReadName Probe = "en.store.probe"
storeReadName ReadRelation = "en.store.read_relation"
storeReadName ReadReverse = "en.store.read_reverse"

data ReadOutcome = RowsRead !Int | ReadFailed

data CompletedRead = CompletedRead
  { readName :: !StoreReadName,
    readObjectType :: !Text,
    readRelation :: !Text,
    readThread :: !Int,
    readStarted :: !Timestamp,
    readEnded :: !Timestamp,
    readOutcome :: !ReadOutcome
  }

newtype StorePublisher = StorePublisher (SpanContext -> [CompletedRead] -> IO ())
