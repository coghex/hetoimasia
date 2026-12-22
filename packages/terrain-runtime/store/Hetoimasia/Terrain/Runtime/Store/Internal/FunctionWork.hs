-- | The byte form of the private work of a three-cell replacement over function ground, beside a closure's in 'TreeWork'
-- ("Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords"). It exists only in a store that takes exact corner contents: in any other
-- its keys are malformed. No planner a request reaches makes any.
--
-- The control record is written as 'functionFragments' values of 'progressChunkBytes', the last padded with zeros, under one key each, so a
-- write always replaces all of it. An output is a record the candidate takes, or a region's mark, under the key its own tree gives it.
--
-- @
-- key  11 fragment(8)                                      9
--      12 tree(1) the key in that tree              10 .. 54   -- 0 runs, 1 links (a mark's key among them), 2 obligations
-- val  a fragment of the control record                   64
--      zeros                                               4   -- an output that deletes
--      1 the value in that tree                      1 .. 70   -- an output that writes; a mark's own value is empty
--
-- control  base(32)      the authority the work is prepared over: arena, content, knowledge, store
--          request(121)  3, then for each tile in tile order: tile(24) observed(8) final(8)
--          changed(1)    the tiles whose cell changes, 1 .. 3
--          outputs(1)    1 .. 15
--          digest(4)     the checksum of every output's key and value, in key order
--          grown(8)      the change in retained bytes the outputs make
--          known(1)      whether the outputs advance the knowledge
--          stage(1)      0 clearing runs, 1 writing outputs, 2 complete
--          place(1)      the output the stage is at; 0 when complete
-- @
--
-- A cell is its four corner lanes as one big-endian word ('cellLanes'), zero for air: every cell has one word.
--
-- State, ownership and lifetime: none. Pure functions.
module Hetoimasia.Terrain.Runtime.Store.Internal.FunctionWork
  ( FunctionControl (..)
  , FunctionStage (..)
  , FunctionOutput (..)
  , packFunctionRequest
  , functionControlBytes
  , functionFragments
  , functionControlKeys
  , encodeFunctionControl
  , decodeFunctionControl
  , functionOutputKey
  , encodeFunctionOutput
  , decodeFunctionOutput
  , functionWorkFrom
  , functionOutputsFrom
  , functionDigest
  , validFunctionKey
  , validFunctionEntry
  ) where

import Control.Monad (guard)
import Data.ByteString (ByteString)
import qualified Data.ByteString as BS hiding (head, index, last, uncons, unpack, unsnoc)
import Data.Maybe (isJust)
import Data.Word (Word32, Word64)
import Hetoimasia.Terrain.Cell (Cell)
import Hetoimasia.Terrain.Changes (CellReplacement (..), maxReplacedCells)
import Hetoimasia.Terrain.Coordinate (RegionCoord)
import Hetoimasia.Terrain.Discovery (Authority, Link (..), Node, Record (..), RecordKey (..), Ring (..), RunValue (..))
import Hetoimasia.Terrain.Palette (Palette)
import Hetoimasia.Terrain.Runtime.Store.Internal.Crc32c (crc32c)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format
import Hetoimasia.Terrain.Runtime.Store.Internal.Ranges (Encoding (..), Field (..), fieldRange, storedAt, tagAt)
import Hetoimasia.Terrain.Runtime.Store.Internal.Records
import Hetoimasia.Terrain.Runtime.Store.Internal.WorkRecords (Codec (..), as, authority, flag, noRecord, number, only, progressChunkBytes, ranged, tag, tile, whole, word, (&.))

-- | How far the candidate has taken the outputs. The keys of the run outputs are cleared first, so what the candidate holds between two
-- steps is part of the base or part of the result.
data FunctionStage
  = -- | The next run output whose key is cleared.
    ClearingRun !Int
  | -- | The next output that is written.
    WritingOutput !Int
  | FunctionComplete
  deriving stock (Eq, Show)

-- | The control record.
data FunctionControl = FunctionControl
  { functionBase ∷ !Authority
  , functionRequest ∷ ![CellReplacement]
  -- ^ Three tiles, in tile order.
  , functionOutputs ∷ !Int
  , functionChecksum ∷ !Word32
  , functionGrown ∷ !Int
  , functionKnown ∷ !Bool
  , functionStage ∷ !FunctionStage
  }
  deriving stock (Eq, Show)

-- | What the candidate takes: a record or its deletion, or the mark of a region a cell changes in.
data FunctionOutput = OutputRecord !RecordKey !(Maybe Record) | OutputMark !RegionCoord
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- The request

-- | A cell as its lanes. One the palette does not assign is a fill with no material, which no reader accepts.
laned ∷ Palette → Codec Cell
laned palette = only (isJust . cellLanes palette) (Codec (be64 . maybe unassigned id . cellLanes palette) (\bs → get (word AnyNumber) bs >>= \(lanes, rest) → (,rest) <$> laneCell palette lanes))
  where
    unassigned = 0x1000 ∷ Word64

request ∷ Palette → Codec [CellReplacement]
request palette = only ascending . Codec (\es → BS.cons (fromIntegral (length es)) (BS.concat (map (put entry) es))) $ \bs →
  get (number FunctionCells Byte) bs >>= \(_, rest) → (\((a, (b, c)), rest') → ([a, b, c], rest')) <$> get (entry &. entry &. entry) rest
  where
    entry = as (\(CellReplacement at observed final) → (at, (observed, final))) (\(at, (observed, final)) → CellReplacement at observed final) (tile &. laned palette &. laned palette)
    ascending es = and (zipWith (\a b → replaceTile a < replaceTile b) es (drop 1 es))

-- | The 121 bytes of a request of three different tiles in tile order, or 'Nothing' for anything else and for a cell the palette does not
-- assign.
packFunctionRequest ∷ Palette → [CellReplacement] → Maybe ByteString
packFunctionRequest palette es = do
  -- counted before it is walked: a request may be of any length
  guard (null (drop maxReplacedCells es))
  let bytes = put (request palette) es
  read' ← whole (request palette) bytes id
  guard (read' == es)
  Just bytes

-- ---------------------------------------------------------------------------
-- The control record

control ∷ Palette → Codec FunctionControl
control palette =
  only inside $
    as
      (\c → (functionBase c, (functionRequest c, (changedIn c, (functionOutputs c, (functionChecksum c, (functionGrown c, (functionKnown c, functionStage c))))))))
      (\(base, (asked, (_, (outputs, (digest, (grown, (known, at))))))) → FunctionControl base asked outputs digest grown known at)
      (counted (authority &. request palette &. small FunctionChanged &. small FunctionOutputs &. number AnyNumber Le32 &. ranged GrownBytes &. flag &. stage))
  where
    small field = as fromIntegral fromIntegral (number field Byte) ∷ Codec Int
    changedIn = changes . functionRequest
    -- the count is the request's own
    counted = only (\(_, (asked, (changed, _))) → changed == changes asked)
    inside c = case functionStage c of
      ClearingRun n → n < functionOutputs c
      WritingOutput n → n < functionOutputs c
      FunctionComplete → True
    stage = Codec (\case ClearingRun n → BS.pack [0, fromIntegral n]; WritingOutput n → BS.pack [1, fromIntegral n]; FunctionComplete → BS.pack [2, 0]) $ \bs → do
      (kind, rest) ← tag bs
      (at, rest') ← get (small FunctionPlace) rest
      case kind of
        0 → Just (ClearingRun at, rest')
        1 → Just (WritingOutput at, rest')
        2 | at == 0 → Just (FunctionComplete, rest')
        _ → Nothing

-- | How many cells a request changes.
changes ∷ [CellReplacement] → Int
changes es = length [() | e ← es, replaceObserved e /= replaceFinal e]

-- | The bytes of a control record before its padding: every one has as many.
functionControlBytes ∷ Int
functionControlBytes = 32 + 121 + 1 + 1 + 4 + 8 + 1 + 1 + 1

-- | How many values the control record takes.
functionFragments ∷ Int
functionFragments = fromInteger (snd (fieldRange FunctionFragment)) + 1

-- | The keys of the control record's values, in order.
functionControlKeys ∷ [ByteString]
functionControlKeys = [BS.cons 11 (be64 (fromIntegral i)) | i ← [0 .. functionFragments - 1]]

-- | The entries of a control record. 'Nothing' for one whose bytes would not read back as it.
encodeFunctionControl ∷ Palette → FunctionControl → Maybe [(ByteString, ByteString)]
encodeFunctionControl palette c = do
  guard (null (drop maxReplacedCells (functionRequest c)))
  let bytes = put (control palette) c
      padded = bytes <> BS.replicate (functionFragments * progressChunkBytes - BS.length bytes) 0
  read' ← decodeFunctionControl palette padded
  guard (read' == c)
  Just (zip functionControlKeys [BS.take progressChunkBytes (BS.drop (i * progressChunkBytes) padded) | i ← [0 ..]])

-- | The control record of its fragments joined in order.
decodeFunctionControl ∷ Palette → ByteString → Maybe FunctionControl
decodeFunctionControl palette bs = do
  guard (BS.length bs == functionFragments * progressChunkBytes)
  (c, rest) ← get (control palette) bs
  guard (BS.all (== 0) rest)
  Just c

-- ---------------------------------------------------------------------------
-- The outputs

functionOutputKey ∷ FunctionOutput → ByteString
functionOutputKey = \case
  OutputRecord key _ → under (treeOfKey key) (encodeKey key)
  OutputMark region → under TreeLinks (markKey region)
  where
    under tree key = BS.cons 12 (BS.cons (treeCode tree) key)

-- | Below every key of these, and below every output's.
functionWorkFrom, functionOutputsFrom ∷ ByteString
functionWorkFrom = BS.singleton 11
functionOutputsFrom = BS.singleton 12

-- | The entry of an output. 'Nothing' for one whose bytes would not read back as it: a record of a history only a recipe has, by its key or by a
-- void it names, or a cell the palette does not assign.
encodeFunctionOutput ∷ RunCells → FunctionOutput → Maybe (ByteString, ByteString)
encodeFunctionOutput cells output = do
  let key = functionOutputKey output
      value = case output of
        OutputRecord _ record → maybe noRecord (BS.cons 1 . encodeValue cells) record
        OutputMark _ → BS.cons 1 markValue
  read' ← decodeFunctionOutput cells key value
  guard (read' == output)
  Just (key, value)

decodeFunctionOutput ∷ RunCells → ByteString → ByteString → Maybe FunctionOutput
decodeFunctionOutput cells k v = do
  (tree, kb) ← outputKeyOf k
  if tree == TreeLinks && isMarkKey kb
    then do
      region ← decodeMarkKey kb
      guard (v == BS.cons 1 markValue)
      Just (OutputMark region)
    else do
      key ← decodeKey tree kb
      guard (nameable key)
      if v == noRecord
        then Just (OutputRecord key Nothing)
        else do
          (written, value) ← tag v
          guard (written == 1)
          record ← decodeValue cells key value
          guard (all functionName (namesOf record))
          Just (OutputRecord key (Just record))
  where
    nameable = \case
      KeyLink node → functionName node
      KeyArea _ → False
      _ → True

-- | The voids a record names beside its key's.
namesOf ∷ Record → [Node]
namesOf = \case
  RecRunWith _ run → maybe [] pure (rvOrigin run)
  RecChild parent → [parent]
  RecLink link ring → [parent | LinkChild parent ← [link]] <> maybe [] pure (ringNext ring)
  RecOwed _ first → [first]
  RecArea _ node → [node]
  RecRun _ → []
  RecMaskRun _ _ → []
  RecRoot _ → []
  RecTodo _ → []
  RecChunkTodo _ → []
  RecProcessed _ → []
  RecWanted → []

-- | The tree an output's key is of, and the key there.
outputKeyOf ∷ ByteString → Maybe (TreeId, ByteString)
outputKeyOf k = do
  (kind, rest) ← tag k
  guard (kind == 12)
  (code, kb) ← tag rest
  tree ← lookup code [(0, TreeRuns), (1, TreeLinks), (2, TreeTodo)]
  Just (tree, kb)

-- | The checksum of the outputs' entries, in key order.
functionDigest ∷ [(ByteString, ByteString)] → Word32
functionDigest es = crc32c (BS.concat [k <> v | (k, v) ← es])

-- ---------------------------------------------------------------------------
-- What a page may hold

-- | Whether a key of 'TreeWork' is one of these, in a store that takes them.
validFunctionKey ∷ RunCells → ByteString → Bool
validFunctionKey cells k = cellsExactCorners cells == AcceptExactCorners && (isJust (fragmentOf k) || isJust (decodeFunctionOutput cells k noRecord) || isJust (decodeFunctionOutput cells k (BS.cons 1 markValue)))

fragmentOf ∷ ByteString → Maybe Int
fragmentOf k = do
  guard (BS.length k == 9 && tagAt k 0 == 11)
  fromIntegral <$> storedAt FunctionFragment Be64 k 1

-- | Whether an entry's key and value are a fragment of a control record or an output, in a store that takes them. A fragment is whole with the
-- others only where they are read together.
validFunctionEntry ∷ RunCells → ByteString → ByteString → Bool
validFunctionEntry cells k v = cellsExactCorners cells == AcceptExactCorners && case fragmentOf k of
  Just i → BS.length v == progressChunkBytes && BS.all (== 0) (BS.drop (functionControlBytes - i * progressChunkBytes) v)
  Nothing → isJust (decodeFunctionOutput cells k v)
