{-# LANGUAGE TypeOperators #-}

-- | Read the active schema source or its structured model from memory.
module En.Schema.Api
  ( -- * Routes
    SchemaRoutes (..),
    schemaRoutesServer,

    -- * Wire types
    SchemaInfoWire (..),
    SchemaModelWire (..),
    SchemaObjectWire (..),
    SchemaRelationWire (..),
    AllowedSubjectWire (..),
    RewriteWire (..),
    SchemaCaveatWire (..),
    CaveatParameterWire (..),

    -- * Handlers
    schemaHandler,
    schemaModelHandler,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), pairs, withObject, (.:), (.:?), (.=))
import Data.Aeson qualified as Aeson
import Data.Generics.Labels ()
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import En.Prelude hiding (children, rewrite, (.=))
import En.Revision (SchemaHash (..))
import En.Schema qualified as Schema
import En.Schema.Render (renderCaveatPredicate)
import En.Servant.Seam (Env (..))
import En.Servant.Wire (unknownVariant)
import Servant (Get, Handler, JSON, type (:>))
import Servant.API.Generic (type (:-))
import Servant.Server.Generic (AsServerT)

-- * Routes

data SchemaRoutes mode = SchemaRoutes
  { readSchema ::
      mode :- "schema" :> Get '[JSON] SchemaInfoWire,
    readSchemaModel ::
      mode :- "schema" :> "model" :> Get '[JSON] SchemaModelWire
  }
  deriving stock (Generic)

schemaRoutesServer :: Env es -> SchemaRoutes (AsServerT Handler)
schemaRoutesServer env =
  SchemaRoutes {readSchema = schemaHandler env, readSchemaModel = schemaModelHandler env}

-- * Wire types

-- | The authorization model the server is currently serving.
--
-- @source@ is the verbatim text the operator wrote, not a rendering of the compiled model:
-- there is no @Schema -> Text@ serializer for the loadable DSL, and the text is in any case
-- what a candidate schema should be diffed against. @origin@ is the file path it was read
-- from, or @builtin-demo@ when @EN_SCHEMA_PATH@ is unset. @loadedAt@ moves on every reload
-- that swaps the model.
--
-- This response carries no @checkedAt@ (see 'En.Check.Api.CheckResponseWire'). That field names
-- the tuple store snapshot a read was evaluated at, and this is not a read of the tuple store —
-- it is server metadata, held in memory, describing no revision. @loadedAt@ is the analogous
-- freshness handle, and it answers the only question a caller can ask of it.
data SchemaInfoWire = SchemaInfoWire
  { source :: !Text,
    hash :: !Text,
    origin :: !Text,
    loadedAt :: !UTCTime
  }
  deriving stock (Generic, Eq, Show)

instance ToJSON SchemaInfoWire where
  toJSON wire =
    Aeson.object
      [ "source" .= (wire ^. #source),
        "hash" .= (wire ^. #hash),
        "origin" .= (wire ^. #origin),
        "loadedAt" .= (wire ^. #loadedAt)
      ]
  toEncoding wire =
    pairs
      ( "source" .= (wire ^. #source)
          <> "hash" .= (wire ^. #hash)
          <> "origin" .= (wire ^. #origin)
          <> "loadedAt" .= (wire ^. #loadedAt)
      )

instance FromJSON SchemaInfoWire where
  parseJSON = withObject "SchemaInfoWire" \o ->
    SchemaInfoWire <$> o .: "source" <*> o .: "hash" <*> o .: "origin" <*> o .: "loadedAt"

data SchemaModelWire = SchemaModelWire
  { hash :: !Text,
    objectTypes :: ![SchemaObjectWire],
    caveats :: ![SchemaCaveatWire]
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data SchemaObjectWire = SchemaObjectWire
  { name :: !Text,
    relations :: ![SchemaRelationWire]
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data SchemaRelationWire = SchemaRelationWire
  { name :: !Text,
    directlyAssignable :: !Bool,
    allowedSubjects :: ![AllowedSubjectWire],
    rewrite :: !RewriteWire
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data AllowedSubjectWire = AllowedSubjectWire
  { objectType :: !Text,
    relation :: !(Maybe Text),
    wildcard :: !Bool
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data RewriteWire
  = StoredRewriteWire
  | RelationRewriteWire !Text
  | ArrowRewriteWire !Text !Text
  | UnionRewriteWire ![RewriteWire]
  | IntersectionRewriteWire ![RewriteWire]
  | ExclusionRewriteWire !RewriteWire !RewriteWire
  | CaveatedRewriteWire !Text !RewriteWire
  deriving stock (Eq, Show)

instance ToJSON RewriteWire where
  toJSON = \case
    StoredRewriteWire -> variant "stored" []
    RelationRewriteWire relation -> variant "relation" ["relation" .= relation]
    ArrowRewriteWire through relation -> variant "arrow" ["through" .= through, "relation" .= relation]
    UnionRewriteWire children -> variant "union" ["children" .= children]
    IntersectionRewriteWire children -> variant "intersection" ["children" .= children]
    ExclusionRewriteWire base subtractSide -> variant "exclusion" ["base" .= base, "subtract" .= subtractSide]
    CaveatedRewriteWire caveat inner -> variant "caveated" ["caveat" .= caveat, "inner" .= inner]
    where
      variant kind fields = Aeson.object ("kind" .= (kind :: Text) : fields)

instance FromJSON RewriteWire where
  parseJSON = withObject "RewriteWire" \o -> do
    kind <- o .: "kind"
    case (kind :: Text) of
      "stored" -> pure StoredRewriteWire
      "relation" -> RelationRewriteWire <$> o .: "relation"
      "arrow" -> ArrowRewriteWire <$> o .: "through" <*> o .: "relation"
      "union" -> UnionRewriteWire <$> o .: "children"
      "intersection" -> IntersectionRewriteWire <$> o .: "children"
      "exclusion" -> ExclusionRewriteWire <$> o .: "base" <*> o .: "subtract"
      "caveated" -> CaveatedRewriteWire <$> o .: "caveat" <*> o .: "inner"
      _ -> unknownVariant "schema rewrite" kind ["stored", "relation", "arrow", "union", "intersection", "exclusion", "caveated"]

data SchemaCaveatWire = SchemaCaveatWire
  { name :: !Text,
    parameters :: ![CaveatParameterWire],
    predicate :: !Text
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data CaveatParameterWire = CaveatParameterWire
  { name :: !Text,
    parameterType :: !Text,
    values :: !(Maybe [Text])
  }
  deriving stock (Eq, Generic, Show)

instance ToJSON CaveatParameterWire where
  toJSON CaveatParameterWire {name, parameterType, values} =
    Aeson.object (["name" .= name, "type" .= parameterType] <> foldMap (\enums -> ["values" .= enums]) values)

instance FromJSON CaveatParameterWire where
  parseJSON = withObject "CaveatParameterWire" \o ->
    CaveatParameterWire <$> o .: "name" <*> o .: "type" <*> o .:? "values"

-- * Handlers

-- | The model this server is serving, right now.
--
-- Not an 'En.Servant.Response.EnResult': it reads one 'ActiveSchema' out of memory and cannot
-- fail, so it has no fault to return into a response alternative. Everything on the API that
-- can fail speaks the shared problem dialect; this operation cannot.
schemaHandler :: Env es -> Handler SchemaInfoWire
schemaHandler Env {readActiveSchema} = do
  active <- liftIO readActiveSchema
  let SchemaHash hash = (active ^. #graph . #hash)
  pure
    SchemaInfoWire
      { source = (active ^. #source),
        hash,
        origin = (active ^. #origin),
        loadedAt = (active ^. #loadedAt)
      }

-- | Project a single active snapshot on demand. The source endpoint keeps its
-- original representation and does not render the model.
schemaModelHandler :: Env es -> Handler SchemaModelWire
schemaModelHandler Env {readActiveSchema} = do
  active <- liftIO readActiveSchema
  let SchemaHash hash = active ^. #graph . #hash
      schema = Schema.unValidSchema (active ^. #validSchema)
  pure
    SchemaModelWire
      { hash,
        objectTypes = [SchemaObjectWire name (map relationToWire (Map.toAscList relations)) | (Schema.ObjectType name, relations) <- Map.toAscList (schema ^. #objectTypes)],
        caveats = map caveatToWire (Map.toAscList (schema ^. #caveats))
      }
  where
    relationToWire (Schema.RelationName name, Schema.Relation _ allowed rewrite) =
      SchemaRelationWire name (Schema.rewriteContainsThis rewrite) (map subjectToWire (Set.toAscList allowed)) (rewriteToWire rewrite)
    subjectToWire (Schema.AllowedSubject (Schema.ObjectType objectType) relation wildcard) =
      AllowedSubjectWire objectType (relationText <$> relation) wildcard
    rewriteToWire = \case
      Schema.This -> StoredRewriteWire
      Schema.ComputedUserset relation -> RelationRewriteWire (relationText relation)
      Schema.TupleToUserset through relation -> ArrowRewriteWire (relationText through) (relationText relation)
      Schema.Union children -> UnionRewriteWire (map rewriteToWire children)
      Schema.Intersection children -> IntersectionRewriteWire (map rewriteToWire children)
      Schema.Exclusion base subtractSide -> ExclusionRewriteWire (rewriteToWire base) (rewriteToWire subtractSide)
      Schema.Caveated (Schema.CaveatName caveat) inner -> CaveatedRewriteWire caveat (rewriteToWire inner)
    relationText (Schema.RelationName name) = name
    caveatToWire (Schema.CaveatName name, Schema.CaveatDefinition _ parameters predicate) =
      SchemaCaveatWire name (map parameterToWire (Map.toAscList parameters)) (renderCaveatPredicate predicate)
    parameterToWire (Schema.CaveatParameterName name, parameterType) =
      case parameterType of
        Schema.ParameterText -> parameter "text"
        Schema.ParameterBool -> parameter "bool"
        Schema.ParameterInteger -> parameter "integer"
        Schema.ParameterTimestamp -> parameter "timestamp"
        Schema.ParameterEnum values -> CaveatParameterWire name "enum" (Just values)
      where
        parameter kind = CaveatParameterWire name kind Nothing
