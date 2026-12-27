-- | Group overlapping post-check metadata requests for one tenant. A check
-- may only share a read which starts /after/ it has requested metadata.
-- In particular, it cannot join a generation or retention query in progress.
module GenerationReads (GenerationReads, newGenerationReads, readGeneration) where

import Control.Concurrent.STM (STM, TMVar, TVar, atomically, check, newEmptyTMVar, newTVarIO, putTMVar, readTMVar, readTVar, writeTVar)
import Data.Maybe (isNothing)
import Data.Text (Text)
import Effectful (Eff, IOE, liftIO, (:>))
import Effectful.Error.Static (Error, catchError, throwError)
import Effectful.Exception (mask, onException)
import En.Error (EnError)
import En.Revision (ConsistencyToken)

-- At most one active group and one waiting group. Other snapshots use
-- their ordinary path immediately. No completed result stays in the stack.
data GenerationReads = GenerationReads !(TVar (Maybe ConsistencyToken)) !(TVar (Maybe (ConsistencyToken, Reply)))

type Result = Either EnError (Maybe Text)

-- Nothing signals that the designated reader was interrupted. Each waiting
-- check can then make its own read with its original schema and token.
type Reply = TMVar (Maybe Result)

data Role = Independent | First | Next !Reply | Join !Reply

newGenerationReads :: IO GenerationReads
newGenerationReads = GenerationReads <$> newTVarIO Nothing <*> newTVarIO Nothing

admit :: GenerationReads -> ConsistencyToken -> STM Role
admit (GenerationReads active pending) token = do
  waiting <- readTVar pending
  case waiting of
    Just (key, reply)
      | key == token -> pure (Join reply)
      | otherwise -> pure Independent
    Nothing -> do
      running <- readTVar active
      case running of
        Nothing -> writeTVar active (Just token) >> pure First
        Just key
          | key == token -> do
              reply <- newEmptyTMVar
              writeTVar pending (Just (token, reply))
              pure (Next reply)
          | otherwise -> pure Independent

readGeneration ::
  (IOE :> es, Error EnError :> es) =>
  GenerationReads ->
  (ConsistencyToken -> Eff es (Maybe Text)) ->
  ConsistencyToken ->
  Eff es (Maybe Text)
readGeneration queue@(GenerationReads active pending) fetch token = mask $ \restore -> do
  let action = restore (fetch token)
      complete = writeTVar active Nothing
      deliver = either throwError pure
  liftIO (atomically (admit queue token)) >>= \case
    Independent -> action
    First -> do
      result <- action `onException` liftIO (atomically complete)
      liftIO (atomically complete)
      pure result
    Join reply -> do
      result <- liftIO (atomically (readTMVar reply))
      maybe action deliver result
    Next reply -> do
      -- Closing admission and claiming the next read are one transaction.
      -- Even if the reader is cancelled while waiting, wake all its callers.
      let start = do
            check . isNothing =<< readTVar active
            writeTVar pending Nothing
            writeTVar active (Just token)
          abandon = writeTVar pending Nothing >> putTMVar reply Nothing
          finish result = liftIO (atomically (complete >> putTMVar reply result))
      liftIO (atomically start) `onException` liftIO (atomically abandon)
      result <- ((Right <$> action) `catchError` (\_ err -> pure (Left err))) `onException` finish Nothing
      finish (Just result)
      deliver result
