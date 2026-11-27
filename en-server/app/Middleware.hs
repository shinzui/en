-- | API-key authentication for @en-server@.
--
-- en-server answers authorization questions, so every caller must prove it is
-- allowed to ask. Keys come from the environment in two tiers: read-write keys
-- may call every endpoint, read-only keys may call only the query endpoints.
--
-- 'presentedSecret' reads the credential, and 'authenticate' verifies it for both
-- server modes.
module Middleware
  ( KeyRole (..),
    ApiKey (..),
    AuthConfig (..),
    RateLimitConfig (..),
    TenantRoute (..),
    authMiddleware,
    tenantAuthMiddleware,
    scrapeOnly,
    rateLimitMiddleware,
    describeRateLimit,
  )
where

import Data.ByteArray (constEq)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as Char8
import Data.Char (toLower)
import Data.Generics.Labels ()
import Data.IORef (atomicModifyIORef', newIORef)
import Data.List (find)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Text
import Data.Word (Word64)
import En.Prelude
import En.Servant.OpenApi (apiKeyHeaderName)
import En.Servant.Problem
  ( problemResponse,
    specPermissionDenied,
    specRateLimited,
    specUnauthenticated,
  )
import GHC.Clock (getMonotonicTimeNSec)
import Network.HTTP.Types (HeaderName, hAuthorization, methodGet, methodPost)
import Network.Wai (Application, Middleware, Request (..), Response)
import Servant.Health.Paths qualified as Health

-- | What a key is allowed to do. 'ReadOnly' keys are rejected on write routes.
data KeyRole = ReadOnly | ReadWrite
  deriving stock (Eq, Show)

data ApiKey = ApiKey
  { -- | Caller identity, e.g. @ci-deployer@. Propagated to inner middleware.
    keyName :: !Text,
    -- | The configured secret matched against the request's credential.
    keySecret :: !ByteString,
    keyRole :: !KeyRole
  }
  deriving stock (Generic)

data AuthConfig
  = -- | Local development only; every caller may read and write.
    AuthDisabled
  | AuthKeys ![ApiKey]
  deriving stock (Generic)

-- | Header carrying the verified caller identity to inner middleware and
-- handlers. Any client-supplied value is stripped before this is set.
callerHeaderName :: HeaderName
callerHeaderName = "X-En-Caller"

-- | Bucket shared by every request that reached the limiter without an
-- authenticated identity: probes, and all traffic under 'AuthDisabled'.
anonymousCaller :: Text
anonymousCaller = "anonymous"

-- | Paths that never require a key: orchestrator liveness and readiness probes
-- cannot conveniently carry credentials. @/metrics@ is deliberately not exempt.
isExemptPath :: Request -> Bool
isExemptPath request =
  rawPathInfo request `elem` Health.healthRawPaths

-- | Routes that mutate the relationship graph, and so require a 'ReadWrite' key.
--
-- Any new write route must be added here, or a read-only key silently gains write
-- access. Relationship query is a read even though its filter travels in a
-- POST body. Unknown POST routes under relationships remain denied.
isWriteRequest :: Request -> Bool
isWriteRequest request =
  case pathInfo request of
    ["v1", "relationships", "query"] -> False
    "v1" : "relationships" : _ -> requestMethod request == methodPost
    _ -> False

-- | Reject every request that does not present a configured API key, and
-- every write attempted with a 'ReadOnly' key.
--
-- On success the request is passed inward with 'callerHeaderName' rewritten to
-- the verified key name; any client-supplied value is removed first so it
-- cannot be forged.
authMiddleware :: AuthConfig -> Middleware
authMiddleware AuthDisabled = id
authMiddleware (AuthKeys keys) = \application request respond ->
  if isExemptPath request
    then application request respond
    else case authenticate id keys request of
      Nothing -> respond unauthenticated
      Just key
        | (key ^. #keyRole) == ReadOnly && isWriteRequest request ->
            respond readOnlyKey
        | otherwise ->
            application (withCaller (key ^. #keyName) request) respond

-- | A configured key paired with the application of the tenant it belongs to.
data TenantRoute = TenantRoute
  { routeKey :: !ApiKey,
    -- | The tenant's stack: everything inside authentication.
    routeApplication :: !Application
  }
  deriving stock (Generic)

-- | Tenant mode's authentication: the key that authenticates a request also chooses the
-- application that serves it.
--
-- Both modes share header parsing, constant-time comparison, 401 and 403 responses, and
-- caller identity. Probe paths go to the process's probe application without a key. The
-- secret selects the tenant whichever header carries it, in one scan over the configured
-- keys.
tenantAuthMiddleware :: Application -> [TenantRoute] -> Application
tenantAuthMiddleware probes routes request respond
  | isExemptPath request = probes request respond
  | otherwise = case authenticate (^. #routeKey) routes request of
      Nothing -> respond unauthenticated
      Just route
        | (route ^. #routeKey . #keyRole) == ReadOnly && isWriteRequest request ->
            respond readOnlyKey
        | otherwise ->
            (route ^. #routeApplication) (withCaller (route ^. #routeKey . #keyName) request) respond

-- | The application of an operator's @EN_METRICS_KEYS@ key: @GET \/metrics@ and nothing
-- else.
--
-- Such a key reads every tenant's metrics and no tenant's data, so every other route --
-- reads included -- is refused with the problem a read-only key's write gets. The key is
-- paired with this application in the same key list as the tenants' keys, so selecting it
-- costs a tenant request nothing.
scrapeOnly :: Application -> Application
scrapeOnly scrape request respond
  | requestMethod request == methodGet,
    pathInfo request == ["metrics"] =
      scrape request respond
  | otherwise = respond scrapeKey

scrapeKey :: Response
scrapeKey =
  problemResponse specPermissionDenied "this API key may only scrape GET /metrics"

-- | Read the API key from either carrier defined by ADR 13. Every credential header
-- must parse and carry the same secret. Compare candidate bytes in constant time because
-- a trusted proxy may inject one value while the client controls the other.
presentedSecret :: Request -> Maybe ByteString
presentedSecret = go Nothing . requestHeaders
  where
    go presented [] = presented
    go presented ((name, value) : headers)
      | name == hAuthorization = bearerSecret value >>= agree presented headers
      | name == apiKeyHeaderName = agree presented headers value
      | otherwise = go presented headers

    agree Nothing headers secret = go (Just secret) headers
    agree presented@(Just first) headers secret
      | constEq first secret = go presented headers
      | otherwise = Nothing

-- | Find the entry whose key matches the presented secret using constant-time comparison.
authenticate :: (entry -> ApiKey) -> [entry] -> Request -> Maybe entry
authenticate keyOf entries request = do
  secret <- presentedSecret request
  find (\entry -> constEq (keyOf entry ^. #keySecret) secret) entries

-- | @Bearer \<secret\>@, with a case-insensitive scheme per RFC 7235.
bearerSecret :: ByteString -> Maybe ByteString
bearerSecret raw =
  case Char8.words raw of
    [scheme, secret] | Char8.map toLower scheme == "bearer" -> Just secret
    _ -> Nothing

withCaller :: Text -> Request -> Request
withCaller name request =
  request
    { requestHeaders =
        (callerHeaderName, Text.encodeUtf8 name)
          : filter ((/= callerHeaderName) . fst) (requestHeaders request)
    }

unauthenticated :: Response
unauthenticated =
  problemResponse specUnauthenticated "missing or invalid API key"

readOnlyKey :: Response
readOnlyKey =
  problemResponse specPermissionDenied "this API key is read-only"

-- * Rate limiting

-- | A token bucket per caller: 'burst' is the bucket capacity, 'ratePerSecond'
-- the refill rate. A 'ratePerSecond' of zero disables limiting entirely.
data RateLimitConfig = RateLimitConfig
  { ratePerSecond :: !Double,
    burst :: !Double
  }
  deriving stock (Generic)

-- | Token count and the monotonic timestamp it was last computed at. Never a
-- wall-clock time: wall clocks jump backwards and would mint free tokens.
data Bucket = Bucket
  { tokens :: !Double,
    lastRefillNs :: !Word64
  }
  deriving stock (Generic)

describeRateLimit :: RateLimitConfig -> Text
describeRateLimit config
  | (config ^. #ratePerSecond) <= 0 = "disabled"
  | otherwise =
      "enabled, rps="
        <> Text.pack (show (config ^. #ratePerSecond))
        <> ", burst="
        <> Text.pack (show (config ^. #burst))

-- | Throttle each caller independently. Runs inside 'authMiddleware' so it can
-- read the verified identity from 'callerHeaderName'.
--
-- Allocates the shared bucket map, hence the 'IO' wrapper.
rateLimitMiddleware :: RateLimitConfig -> IO Middleware
rateLimitMiddleware config
  | (config ^. #ratePerSecond) <= 0 = pure id
  | otherwise = do
      buckets <- newIORef Map.empty
      pure \application request respond ->
        if isExemptPath request
          then application request respond
          else do
            now <- getMonotonicTimeNSec
            admitted <-
              atomicModifyIORef' buckets (admit config (callerOf request) now)
            if admitted
              then application request respond
              else respond rateLimited

-- | Refill the caller's bucket for the elapsed time, then spend one token if
-- one is available.
admit :: RateLimitConfig -> Text -> Word64 -> Map Text Bucket -> (Map Text Bucket, Bool)
admit config caller now buckets =
  if refilled >= 1
    then (Map.insert caller (Bucket (refilled - 1) now) buckets, True)
    else (Map.insert caller (Bucket refilled now) buckets, False)
  where
    bucket = Map.findWithDefault (Bucket (config ^. #burst) now) caller buckets
    elapsedSeconds = fromIntegral (now - (bucket ^. #lastRefillNs)) / 1e9
    refilled = min (config ^. #burst) ((bucket ^. #tokens) + elapsedSeconds * (config ^. #ratePerSecond))

callerOf :: Request -> Text
callerOf request =
  maybe
    anonymousCaller
    Text.decodeUtf8Lenient
    (lookup callerHeaderName (requestHeaders request))

rateLimited :: Response
rateLimited =
  problemResponse specRateLimited "rate limit exceeded"
