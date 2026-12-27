module TraceEncoding (encodeTraceRequest, encodeCompletedRequest) where

import Data.Bits (shiftL, shiftR, (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Builder (Builder)
import Data.ByteString.Builder qualified as Builder
import Data.ByteString.Lazy qualified as Lazy
import Data.HashMap.Strict (HashMap)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (readIORef)
import Data.ProtoLens.Encoding (encodeMessage)
import Data.ProtoLens.Encoding.Bytes (putVarInt)
import Data.Text (Text)
import Data.Text.Encoding qualified as Text
import Data.Vector (Vector)
import Data.Vector qualified as Vector
import Data.Word (Word32, Word64)
import Lens.Micro ((^.))
import OpenTelemetry.Attributes qualified as Attr
import OpenTelemetry.Common (optionalTimestampToMaybe)
import OpenTelemetry.Exporter.OTLP.Span (immutableSpansToProtobuf)
import OpenTelemetry.Propagator.W3CTraceContext (encodeTraceStateFull)
import OpenTelemetry.Resource qualified as Resource
import OpenTelemetry.Trace.Core qualified as OTel
import OpenTelemetry.Trace.Id (newSpanId, spanIdBytes, traceIdBytes)
import OpenTelemetry.Trace.Id.Generator.Default (defaultIdGenerator)
import OpenTelemetry.Util qualified as SpanData
import Proto.Opentelemetry.Proto.Trace.V1.Trace_Fields qualified as Fields
import StoreSpan (CompletedRead (..), ReadOutcome (..), storeReadName)

-- Length prefixes are computed as fields are assembled. Nested messages share
-- the final Builder instead of each producing a strict ByteString first.
data Sized = Sized !Int !Builder

instance Semigroup Sized where
  Sized size build <> Sized otherSize otherBuild = Sized (size + otherSize) (build <> otherBuild)

instance Monoid Sized where
  mempty = Sized 0 mempty

encodeTraceRequest :: HashMap OTel.InstrumentationLibrary (Vector OTel.ImmutableSpan) -> IO ByteString
encodeTraceRequest batches = do
  scopes <- traverse encodeScope groups
  let resourceAttrs = Resource.getMaterializedResourcesAttributes resources
      request = nested 1 (nested 1 (attributes 1 resourceAttrs) <> mconcat scopes)
      Sized _ build = request
  pure (Lazy.toStrict (Builder.toLazyByteString build))
  where
    groups = HashMap.toList batches
    resources = case groups of
      (_, first) : _
        | Just span' <- first Vector.!? 0 ->
            OTel.getTracerProviderResources (OTel.getTracerTracerProvider (OTel.spanTracer span'))
      _ -> Resource.emptyMaterializedResources

-- The default sampler samples the children of a sampled local server span.
-- Encode its completed reads without constructing mutable SDK spans.
encodeCompletedRequest :: Resource.MaterializedResources -> OTel.InstrumentationLibrary -> [(OTel.SpanContext, CompletedRead)] -> IO ByteString
encodeCompletedRequest resources library entries = do
  spans <- traverse encodeRead entries
  let scope = text 1 (OTel.libraryName library) <> text 2 (OTel.libraryVersion library)
      resource = attributes 1 (Resource.getMaterializedResourcesAttributes resources)
      Sized _ build = nested 1 (nested 1 resource <> nested 2 (nested 1 scope <> mconcat spans))
  pure (Lazy.toStrict (Builder.toLazyByteString build))
  where
    encodeRead (parent, entry) = do
      sid <- newSpanId defaultIdGenerator
      let flags = OTel.traceFlags parent
          childFlags = OTel.setSampled (if OTel.isRandom flags then OTel.setRandom OTel.defaultTraceFlags else OTel.defaultTraceFlags)
          outcome = readOutcome entry
      pure $
        nested 2 $
          blob 1 (traceIdBytes (OTel.traceId parent))
            <> blob 2 (spanIdBytes sid)
            <> blobUnlessEmpty 3 (encodeTraceStateFull (OTel.traceState parent))
            <> blob 4 (spanIdBytes (OTel.spanId parent))
            <> text 5 (storeReadName (readName entry))
            <> number 6 3
            <> fixed64 7 (OTel.timestampNanoseconds (readStarted entry))
            <> fixed64 8 (OTel.timestampNanoseconds (readEnded entry))
            <> storeSystemAttribute
            <> storeAttribute "en.object_type" (blob 1 (Text.encodeUtf8 (readObjectType entry)))
            <> storeAttribute "en.relation" (blob 1 (Text.encodeUtf8 (readRelation entry)))
            <> storeAttribute "thread.id" (integerValue (readThread entry))
            <> outcomeAttribute outcome
            <> nested 15 (outcomeStatus outcome)
            <> fixed32 16 (fromIntegral (OTel.traceFlagsValue childFlags))

    outcomeAttribute (RowsRead count) = storeAttribute "en.rows" (integerValue count)
    outcomeAttribute ReadFailed = mempty
    outcomeStatus (RowsRead _) = mempty
    outcomeStatus ReadFailed = status (OTel.Error "store read failed")

storeSystemAttribute :: Sized
storeSystemAttribute = storeAttribute "db.system.name" (blob 1 "postgresql")

storeAttribute :: ByteString -> Sized -> Sized
storeAttribute key value = nested 9 (blob 1 key <> nested 2 value)

integerValue :: Int -> Sized
integerValue value = tag 3 0 <> varint (fromIntegral value)

encodeScope :: (OTel.InstrumentationLibrary, Vector OTel.ImmutableSpan) -> IO Sized
encodeScope (library, spans) = do
  encoded <- Vector.mapM (encodeSpan library) spans
  let scope = text 1 (OTel.libraryName library) <> text 2 (OTel.libraryVersion library)
  pure (nested 2 (nested 1 scope <> Vector.foldl' (<>) mempty encoded))

encodeSpan :: OTel.InstrumentationLibrary -> OTel.ImmutableSpan -> IO Sized
encodeSpan library span' = do
  hot <- readIORef (OTel.spanHot span')
  if SpanData.appendOnlyBoundedCollectionSize (OTel.hotEvents hot) /= 0
    || SpanData.appendOnlyBoundedCollectionSize (OTel.hotLinks hot) /= 0
    then do
      standard <- immutableSpansToProtobuf (HashMap.singleton library (Vector.singleton span'))
      case Vector.toList (standard ^. Fields.vec'resourceSpans) of
        [resource]
          | [scope] <- resource ^. Fields.scopeSpans,
            [proto] <- Vector.toList (scope ^. Fields.vec'spans) ->
              pure (blob 2 (encodeMessage proto))
        _ -> fail "canonical OTLP conversion did not return the single supplied span"
    else do
      parent <- maybe (pure mempty) (fmap (spanIdBytes . OTel.spanId) . OTel.getSpanContext) (OTel.spanParent span')
      let context = OTel.spanContext span'
          start = OTel.timestampNanoseconds (OTel.spanStart span')
          end = maybe start OTel.timestampNanoseconds (optionalTimestampToMaybe (OTel.hotEnd hot))
          attrs = OTel.hotAttributes hot
      pure $
        nested 2 $
          blobUnlessEmpty 1 (traceIdBytes (OTel.traceId context))
            <> blobUnlessEmpty 2 (spanIdBytes (OTel.spanId context))
            <> blobUnlessEmpty 3 (encodeTraceStateFull (OTel.traceState context))
            <> blobUnlessEmpty 4 parent
            <> text 5 (OTel.hotName hot)
            <> number 6 (spanKind (OTel.spanKind span'))
            <> fixed64 7 start
            <> fixed64 8 end
            <> attributes 9 attrs
            <> number 10 (fromIntegral (Attr.getDropped attrs))
            <> number 12 (fromIntegral (SpanData.appendOnlyBoundedCollectionDroppedElementCount (OTel.hotEvents hot)))
            <> number 14 (fromIntegral (SpanData.appendOnlyBoundedCollectionDroppedElementCount (OTel.hotLinks hot)))
            <> nested 15 (status (OTel.hotStatus hot))
            <> fixed32 16 (fromIntegral (OTel.traceFlagsValue (OTel.traceFlags context)))

spanKind :: OTel.SpanKind -> Word64
spanKind = \case
  OTel.Internal -> 1
  OTel.Server -> 2
  OTel.Client -> 3
  OTel.Producer -> 4
  OTel.Consumer -> 5

status :: OTel.SpanStatus -> Sized
status = \case
  OTel.Unset -> mempty
  OTel.Ok -> number 3 1
  OTel.Error message -> text 2 message <> number 3 2

attributes :: Word64 -> Attr.Attributes -> Sized
attributes field = HashMap.foldlWithKey' append mempty . Attr.getAttributeMap
  where
    append fields key attribute = fields <> nested field (text 1 key <> nested 2 (value attribute))
    value (Attr.AttributeValue scalar) = primitive scalar
    value (Attr.AttributeArray array) = nested 5 (foldl' (\fields scalar -> fields <> nested 1 (primitive scalar)) mempty array)

primitive :: Attr.PrimitiveAttribute -> Sized
primitive = \case
  Attr.TextAttribute value -> blob 1 (Text.encodeUtf8 value)
  Attr.BoolAttribute value -> tag 2 0 <> varint (if value then 1 else 0)
  Attr.IntAttribute value -> tag 3 0 <> varint (fromIntegral value)
  Attr.DoubleAttribute value -> tag 4 1 <> Sized 8 (Builder.doubleLE value)

text :: Word64 -> Text -> Sized
text field = blobUnlessEmpty field . Text.encodeUtf8

blobUnlessEmpty :: Word64 -> ByteString -> Sized
blobUnlessEmpty field value
  | Bytes.null value = mempty
  | otherwise = blob field value

blob :: Word64 -> ByteString -> Sized
blob field value = nested field (Sized (Bytes.length value) (Builder.byteString value))

nested :: Word64 -> Sized -> Sized
nested field payload@(Sized size _) = tag field 2 <> varint (fromIntegral size) <> payload

number :: Word64 -> Word64 -> Sized
number _ 0 = mempty
number field value = tag field 0 <> varint value

fixed32 :: Word64 -> Word32 -> Sized
fixed32 _ 0 = mempty
fixed32 field value = tag field 5 <> Sized 4 (Builder.word32LE value)

fixed64 :: Word64 -> Word64 -> Sized
fixed64 _ 0 = mempty
fixed64 field value = tag field 1 <> Sized 8 (Builder.word64LE value)

tag :: Word64 -> Word64 -> Sized
tag field wireType = varint (field `shiftL` 3 .|. wireType)

varint :: Word64 -> Sized
varint value = Sized (varintSize value) (putVarInt value)
  where
    varintSize n
      | n < 128 = 1
      | otherwise = 1 + varintSize (n `shiftR` 7)
