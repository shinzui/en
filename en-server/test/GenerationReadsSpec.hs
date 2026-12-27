module GenerationReadsSpec (generationReadTests) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (Async, asyncThreadId, cancel, wait, withAsync)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (unless)
import Data.Text (Text)
import Effectful (Eff, IOE, liftIO, runEff)
import Effectful.Error.Static (Error, runErrorNoCallStack, throwError)
import En.Error (EnError (..))
import En.Revision (ConsistencyToken (..))
import GHC.Conc (BlockReason (BlockedOnSTM), ThreadStatus (ThreadBlocked), threadStatus)
import GenerationReads
import System.Timeout (timeout)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertFailure, testCase, (@?=))

type Fetch = Eff '[Error EnError, IOE] (Maybe Text)

check :: GenerationReads -> ConsistencyToken -> Fetch -> IO (Either EnError (Maybe Text))
check queue token action =
  runEff (runErrorNoCallStack (readGeneration queue (const action) token))

-- Wait for actual admission, rather than relying on a sleep to order callers.
blocked :: Async a -> IO ()
blocked worker = do
  status <- threadStatus (asyncThreadId worker)
  unless (status == ThreadBlocked BlockedOnSTM) (threadDelay 1000 >> blocked worker)

bounded :: IO () -> IO ()
bounded test = timeout 5000000 test >>= maybe (assertFailure "metadata readers did not finish") pure

key :: ConsistencyToken
key = ConsistencyToken "one-snapshot"

-- Hold the initial fetch after it has started. Later calls must wait for
-- a fresh read even though they present the same token.
withActive :: (GenerationReads -> IO () -> IO ()) -> IO ()
withActive test = bounded do
  queue <- newGenerationReads
  entered <- newEmptyMVar
  release <- newEmptyMVar
  let action = liftIO (putMVar entered () >> takeMVar release) >> pure (Just "first")
  withAsync (check queue key action) \first -> do
    takeMVar entered
    test queue (putMVar release ())
    wait first >>= (@?= Right (Just "first"))
    check queue key (pure (Just "fresh")) >>= (@?= Right (Just "fresh"))

generationReadTests :: TestTree
generationReadTests =
  testGroup
    "overlapping post-check metadata reads"
    [ testCase "only checks waiting before the next read share its result" $
        withActive \queue release -> do
          started <- newEmptyMVar
          finish <- newEmptyMVar
          let next = liftIO (putMVar started () >> takeMVar finish) >> pure (Just "second")
          withAsync (check queue key next) \leader -> do
            blocked leader
            withAsync (check queue key (pure (Just "unexpected"))) \peer -> do
              blocked peer
              check queue (ConsistencyToken "another-snapshot") (pure (Just "different")) >>= (@?= Right (Just "different"))
              other <- newGenerationReads
              check other key (pure (Just "other-tenant")) >>= (@?= Right (Just "other-tenant"))
              release
              takeMVar started
              withAsync (check queue key (pure (Just "late"))) \late -> do
                blocked late
                putMVar finish ()
                wait leader >>= (@?= Right (Just "second"))
                wait peer >>= (@?= Right (Just "second"))
                wait late >>= (@?= Right (Just "late")),
      testCase "a post-read retention error reaches every waiting check" $
        withActive \queue release -> do
          let expired = ConsistencyTokenExpired "history expired"
          withAsync (check queue key (throwError expired)) \leader -> do
            blocked leader
            withAsync (check queue key (pure (Just "unexpected"))) \peer -> do
              blocked peer
              release
              wait leader >>= (@?= Left expired)
              wait peer >>= (@?= Left expired),
      testCase "cancelling the pending reader releases its peers" $
        withActive \queue release -> do
          withAsync (check queue key (pure (Just "cancelled"))) \leader -> do
            blocked leader
            withAsync (check queue key (pure (Just "retry"))) \peer -> do
              blocked peer
              cancel leader
              wait peer >>= (@?= Right (Just "retry"))
              release,
      testCase "cancelling a shared read releases its peers and the active slot" $
        withActive \queue release -> do
          started <- newEmptyMVar
          pause <- newEmptyMVar
          withAsync (check queue key (liftIO (putMVar started () >> takeMVar pause))) \leader -> do
            blocked leader
            withAsync (check queue key (pure (Just "retry"))) \peer -> do
              blocked peer
              release
              takeMVar started
              cancel leader
              wait peer >>= (@?= Right (Just "retry"))
    ]
