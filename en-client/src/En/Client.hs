-- | Typed Haskell client for the standalone en service.
--
-- The operations live under the @\/v1@ path prefix, which is carried in the API type
-- rather than in the 'Servant.Client.BaseUrl'. Point the 'Servant.Client.ClientEnv' at
-- the host root (e.g. @http:\/\/localhost:8080@) and the client appends @\/v1@ itself.
--
-- Every operation answers with an 'EnResult'. Engine and validation failures arrive as
-- 'EnClientError', 'EnUnprocessable', 'EnInternal', or 'EnUnavailable' — values to pattern-match, each
-- carrying an 'En.Servant.Problem.ProblemDetails' whose @code@ is stable and whose
-- @retryable@ says whether retrying can help. They are /not/ raised as
-- 'Servant.Client.ClientError'; that is reserved for transport failures and for errors
-- raised before a handler runs (an unmatched route, a malformed body, a rejected API
-- key), which are not part of the API type.
--
-- @
-- result <- runClientM ((enClient ^. #check) request) clientEnv
-- case result of
--     Left transportError -> …
--     Right (EnOk response) -> …
--     Right (EnUnavailable envelope) | envelope ^. #retryable -> retryLater
--     Right (EnClientError envelope) -> reportBug (envelope ^. #code)
--     …
-- @
module En.Client
  ( EnClient (..),
    enClient,
    chainFrom,
    module En.Servant.API,
  )
where

import Data.Generics.Labels ()
import En.Prelude
import En.Servant.API
import Relay.Pagination.Servant (ClientPage)
import Servant.Client (ClientM)
import Servant.Client.Generic (AsClientT, genericClient)
import Prelude hiding (lookup)

data EnClient = EnClient
  { writeTuples :: WriteTuplesRequestWire -> ClientM (EnResult WriteTuplesResponseWire),
    deleteTuples :: DeleteTuplesRequestWire -> ClientM (EnResult WriteTuplesResponseWire),
    readRelationships :: ClientPage -> ReadRelationshipsRequestWire -> ClientM RelationshipPageResult,
    deleteRelationships :: DeleteRelationshipsRequestWire -> ClientM (EnResult DeleteRelationshipsResponseWire),
    check :: CheckRequestWire -> ClientM (EnResult CheckResponseWire),
    explainCheck :: CheckRequestWire -> ClientM (EnResult ExplainCheckResponseWire),
    batchCheck :: BatchCheckRequestWire -> ClientM (EnResult BatchCheckResponseWire),
    lookup :: LookupRequestWire -> ClientM (EnResult LookupPageWire),
    lookupSubjects :: LookupSubjectsRequestWire -> ClientM (EnResult LookupSubjectsPageWire),
    expand :: ExpandRequestWire -> ClientM (EnResult ExpandTreeWire),
    watch :: WatchRequestWire -> ClientM (EnResult WatchResponseWire),
    -- | Grant-specific outcomes are typed values: the shared error tail plus 403 when
    --     the decision is not Allowed and 404 when minting is disabled.
    mintGrant :: MintGrantRequestWire -> ClientM MintGrantResult,
    -- | Not an 'EnResult': @GET \/v1\/schema@ has no failure alternative to return into.
    readSchema :: ClientM SchemaInfoWire,
    readSchemaModel :: ClientM SchemaModelWire
  }

-- | Built from servant's 'genericClient', which derives one client function per field of
-- the 'En.Servant.API.EnApi' record. Association is by field name, so adding a route to the
-- record cannot silently rebind the others — the fragility the positional @:\<|\>@
-- destructuring this replaced was subject to. The @:: EnApi (AsClientT ClientM)@ annotation
-- fixes the client monad to 'ClientM'.
--
-- 'EnApi' mounts one sub-record per concept slice, so the derived client is nested: the
-- umbrella yields the five slice clients, and each slice client yields its operations. This
-- flat 'EnClient' is projected from them, one field at a time, so callers keep one flat
-- client record and read its operations with generic-lens labels.
enClient :: EnClient
enClient =
  EnClient
    { writeTuples,
      deleteTuples,
      readRelationships,
      deleteRelationships,
      check,
      explainCheck,
      batchCheck,
      lookup,
      lookupSubjects,
      expand,
      watch,
      mintGrant,
      readSchema,
      readSchemaModel
    }
  where
    api = genericClient :: EnApi (AsClientT ClientM)
    relationships = api ^. #relationships
    checks = api ^. #checks
    lookups = api ^. #lookups
    expands = api ^. #expands
    schema = api ^. #schema
    writeTuples = relationships ^. #writeTuples
    deleteTuples = relationships ^. #deleteTuples
    readRelationships = relationships ^. #readRelationships
    deleteRelationships = relationships ^. #deleteRelationships
    watch = relationships ^. #watch
    check = checks ^. #check
    explanations = api ^. #explanations
    explainCheck = explanations ^. #explainCheck
    batchCheck = checks ^. #batchCheck
    mintGrant = checks ^. #mintGrant
    lookup = lookups ^. #lookup
    lookupSubjects = lookups ^. #lookupSubjects
    expand = expands ^. #expand
    readSchema = schema ^. #readSchema
    readSchemaModel = schema ^. #readSchemaModel

-- | Ask for a read at least as fresh as a previous response's @checkedAt@.
--
-- Every read response carries the token it was evaluated at. Feeding that token to
-- the next read chains the two: the second observes everything the first observed.
--
-- @
-- EnOk decided <- runClientM ((enClient ^. #check) request) clientEnv
-- let chained = followUp & #consistency .~ chainFrom (decided ^. #checkedAt)
-- EnOk page <- runClientM ((enClient ^. #lookup) chained) clientEnv
-- @
chainFrom :: Text -> ConsistencyWire
chainFrom =
  AtLeastAsFreshWire
