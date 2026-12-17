-- | TRA-14: the canonical cutout and unit-normal map assets, proved
-- independently of the code that bakes them.
--
-- The committed PNGs under @packages/terrain-render-2d/test-data/content/textures/facemap/@ are
-- decoded and compared texel by texel with "Test.TerrainRender2D.MapAssets.Reference",
-- which works from a hand-stated height function per corner mask by its own method and
-- states every expected byte by hand. The baker's pure evaluation is compared with it at
-- exact rational boundary points, where the tie rule decides. The generator is
-- driven through its command-line function over temporary directories, and its
-- negative controls change copies, never the committed files.
--
-- This is CPU proof of the assets only. Sampling by the GPU, raster edges,
-- picking, lighting, depth composition and offscreen readback remain TRA-15,
-- TRA-16 and TRA-17.
module Test.TerrainRender2D.MapAssets (spec) where

import Control.Monad (forM, forM_, when)
import qualified Data.ByteString as ByteString
import Data.Char (toUpper)
import Data.List (nub, sort, sortOn)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Hetoimasia.Terrain.Geometry (FaceKind (..), V3 (..))
import Hetoimasia.Terrain.MapBake.Bake
  ( Facet (..)
  , MapProblem (..)
  , MixedTexel (..)
  , Texel (..)
  , canvasProblems
  , decodeNormal
  , mixedAt
  , opaqueNormalValid
  , ordinaryAt
  )
import Hetoimasia.Terrain.MapBake.Catalog
  ( Lookup (..)
  , MapKey (..)
  , MapRole (..)
  , allLookups
  , catalogBound
  , catalogKeys
  , lookupFor
  , mapBytes
  , mapFileName
  , mapIdentifier
  )
import Hetoimasia.Terrain.MapGen.Cli (Outcome (..), runCli)
import Hetoimasia.Terrain.MapGen.Evidence (JoinedView (..), evidenceFiles, joinedTitleLines, knownAndFogKeys, textWidth)
import Hetoimasia.Terrain.MapGen.Generate (Discrepancy (..), compareCatalog, describeDiscrepancy, generate)
import Hetoimasia.Terrain.MapGen.Inputs (loadInputs)
import Hetoimasia.Terrain.MapGen.Png (decodeRgba, encodeRgba)
import Hetoimasia.Terrain.Shape
  ( CornerMask
  , Side (..)
  , ViewFacing (..)
  , allViewFacings
  , cornerMaskValue
  , mkCornerMask
  )
import System.Directory (copyFile, createDirectoryIfMissing, doesFileExist, listDirectory, removeFile)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Test.TerrainRender2D.Art (Json (..), field, findUpwards, fixtureDirectory, loadFile, loadFixture, parseJson, sha256Hex, texturesDirectory)
import Test.TerrainRender2D.Fixtures (maskNo)
import Test.TerrainRender2D.MapAssets.Reference

-- ---------------------------------------------------------------------------
-- Loading

catalogDirectory ∷ FilePath
catalogDirectory = texturesDirectory </> "facemap"

type Texels = ByteString.ByteString

texel ∷ Texels → Int → Int → (Int, Int, Int, Int)
texel bytes x y = (at 0, at 1, at 2, at 3)
  where
    at c = fromIntegral (ByteString.index bytes (4 * (y * 96 + x) + c))

allTexelCoordinates ∷ [(Int, Int)]
allTexelCoordinates = [(i, j) | j ← [0 .. 63], i ← [0 .. 95]]

decodeTexels ∷ String → ByteString.ByteString → IO Texels
decodeTexels name bytes = case decodeRgba bytes of
  Right (96, 64, texels) → pure texels
  Right (w, h, _) → expectationFailure' (name <> " is " <> show w <> "x" <> show h) >> pure ByteString.empty
  Left why → expectationFailure' (name <> ": " <> why) >> pure ByteString.empty

expectationFailure' ∷ String → IO ()
expectationFailure' = expectationFailure

loadMap ∷ MapKey → IO Texels
loadMap key = loadFile (catalogDirectory </> mapFileName key) >>= decodeTexels (mapFileName key)

loadPlain ∷ FilePath → IO Texels
loadPlain relative = loadFile relative >>= decodeTexels relative

centre ∷ Int → Int → (Rational, Rational)
centre i j = (fromIntegral i + 1 / 2, fromIntegral j + 1 / 2)

maskValue ∷ CornerMask → Int
maskValue = cornerMaskValue

-- | The catalog entry of an occupied mask at a facing.
lookupAt ∷ ViewFacing → CornerMask → Lookup
lookupAt facing mask = fromMaybe (error ("no catalog entry for mask " <> show (cornerMaskValue mask))) (lookupFor facing mask)

-- | The reference's frontmost facet at every texel centre, per corner mask @1..15@, computed once.
refOrdinaryTables ∷ [Map.Map (Int, Int) (Maybe RefHit)]
refOrdinaryTables =
  [Map.fromList [((i, j), refFrontmost mask (centre i j)) | (i, j) ← allTexelCoordinates] | mask ← [1 .. 15]]

-- | The reference's mixed part at every texel centre, per corner mask @1..14@, computed once.
refMixedTables ∷ [Map.Map (Int, Int) RefMixed]
refMixedTables = [Map.fromList [((i, j), refMixed mask (centre i j)) | (i, j) ← allTexelCoordinates] | mask ← [1 .. 14]]

refOrdinary ∷ Int → Map.Map (Int, Int) (Maybe RefHit)
refOrdinary mask = refOrdinaryTables !! (mask - 1)

refMixedAt ∷ Int → Map.Map (Int, Int) RefMixed
refMixedAt mask = refMixedTables !! (mask - 1)

bytesOf ∷ RefFacet → (Int, Int, Int, Int)
bytesOf facet = let (r, g, b) = expectedBytes facet in (r, g, b, 255)

clear ∷ (Int, Int, Int, Int)
clear = (0, 0, 0, 0)

-- ---------------------------------------------------------------------------

spec ∷ Spec
spec = describe "TRA-14 canonical cutout and normal-map assets" $ do
  catalogSpec
  beforeAll (forM catalogKeys (\key → (,) key <$> loadMap key)) $ do
    referenceSpec
    mixedSpec
    normalsSpec
  tieSpec
  beforeAll (forM catalogKeys (\key → (,) key <$> loadMap key)) $ do
    joinedSpec
    wallSpec
  samplingSpec
  generatorSpec
  provenanceSpec

-- ---------------------------------------------------------------------------
-- The catalog and its rotated lookup

-- | One positive quarter turn of a four-bit corner mask: each raised corner moves
-- north-west to north-east to south-east to south-west to north-west, written by hand.
turnMask ∷ Int → Int
turnMask b = (b * 2) `mod` 16 + b `div` 8

facingTurnsExpected ∷ ViewFacing → Int
facingTurnsExpected FaceSouth = 0
facingTurnsExpected FaceWest = 3
facingTurnsExpected FaceNorth = 2
facingTurnsExpected FaceEast = 1

expectedView ∷ ViewFacing → Int → Int
expectedView facing world = iterate turnMask world !! facingTurnsExpected facing

two ∷ Int → String
two n = (if n < 10 then "0" else "") <> show n

catalogSpec ∷ Spec
catalogSpec = describe "the catalog and its lookup" $ do
  it "holds exactly the 43 authored maps: 15 ordinary and a known/cover pair for each of the 14 partial masks" $ do
    length catalogKeys `shouldBe` 43
    catalogBound `shouldBe` 43
    sort [maskValue m | MapKey Ordinary m ← catalogKeys] `shouldBe` [1 .. 15]
    sort [maskValue m | MapKey KnownPart m ← catalogKeys] `shouldBe` [1 .. 14]
    sort [maskValue m | MapKey FogPart m ← catalogKeys] `shouldBe` [1 .. 14]
    length (nub (map mapIdentifier catalogKeys)) `shouldBe` 43
    length (nub (map mapFileName catalogKeys)) `shouldBe` 43

  it "selects, for every world mask and facing, the catalog entry of the mask turned by the facing's quarter turns" $
    forM_ allViewFacings $ \facing → forM_ [1 .. 15] $ \world → do
      let entry = lookupAt facing (maskNo world)
          view = expectedView facing world
      maskValue (lookupView entry) `shouldBe` view
      lookupOrdinary entry `shouldBe` MapKey Ordinary (maskNo view)
      lookupFullFog entry `shouldBe` MapKey Ordinary (maskNo 15)
      fmap (\(k, f) → (mapIdentifier k, mapIdentifier f)) (lookupMixed entry)
        `shouldBe` (if view == 15 then Nothing else Just ("corner." <> two view <> ".known", "corner." <> two view <> ".fog"))

  it "turns the fifteen world masks as a bijection at every facing, and four quarter turns restore each" $ do
    forM_ allViewFacings $ \facing →
      sort [maskValue (lookupView (lookupAt facing (maskNo w))) | w ← [1 .. 15]] `shouldBe` [1 .. 15]
    forM_ [1 .. 15] $ \world → do
      iterate turnMask world !! 4 `shouldBe` world
      -- East is one turn and West three: selecting through one after the other is the identity.
      let east = expectedView FaceEast world
      expectedView FaceWest east `shouldBe` world
    length allLookups `shouldBe` 60

  it "holds no map for air or for the full block's mixed pair, and says so instead of returning an empty canvas" $ do
    let air = either (error . show) id (mkCornerMask 0)
    forM_ allViewFacings $ \facing → lookupFor facing air `shouldBe` Nothing
    mapBytes (MapKey Ordinary air) `shouldBe` Nothing
    mapBytes (MapKey KnownPart air) `shouldBe` Nothing
    mapBytes (MapKey KnownPart (maskNo 15)) `shouldBe` Nothing
    mapBytes (MapKey FogPart (maskNo 15)) `shouldBe` Nothing
    fmap ByteString.length (mapBytes (MapKey Ordinary (maskNo 15))) `shouldBe` Just (4 * 96 * 64)
    -- The bake itself is total: air is clear, and its cover is everywhere the cube is.
    ordinaryAt air (48, 32) `shouldBe` Clear
    mixedAt air (48, 32) `shouldSatisfy` (\t → case t of MixedFog _ → True; _ → False)
    -- The evidence composite of the full block shows its ordinary map as the known part and no cover.
    forM_ allViewFacings $ \facing → case lookupFor facing (maskNo 15) of
      Just entry → knownAndFogKeys entry `shouldBe` (MapKey Ordinary (maskNo 15), Nothing)
      Nothing → expectationFailure "the full block has no entry"
    case lookupFor FaceSouth (maskNo 3) of
      Just entry → knownAndFogKeys entry `shouldBe` (MapKey KnownPart (maskNo 3), Just (MapKey FogPart (maskNo 3)))
      Nothing → expectationFailure "mask 3 has no entry"

  it "keeps mask 15 fixed under every facing, as the full block the generic fog is" $
    forM_ allViewFacings $ \facing → do
      maskValue (lookupView (lookupAt facing (maskNo 15))) `shouldBe` 15
      lookupMixed (lookupAt facing (maskNo 15)) `shouldBe` Nothing

-- ---------------------------------------------------------------------------
-- Every committed map against the independent reference

type Loaded = [(MapKey, Texels)]

mapOf ∷ Loaded → MapRole → Int → Texels
mapOf loaded role mask = fromMaybe ByteString.empty (lookup (MapKey role (maskNo mask)) loaded)

-- | The colours of a map's opaque texels, sorted and without repeats.
coloursOf ∷ Texels → [(Int, Int, Int)]
coloursOf t = sort (nub [(r, g, b) | (i, j) ← allTexelCoordinates, let (r, g, b, a) = texel t i j, a == 255])

opaqueCount ∷ Texels → Int
opaqueCount t = length [() | (i, j) ← allTexelCoordinates, let (_, _, _, a) = texel t i j, a == 255]

referenceSpec ∷ SpecWith Loaded
referenceSpec = describe "the committed maps against the independent reference" $ do
  it "are 96 x 64 RGBA8 canvases whose every texel has binary alpha and, where opaque, a profile-valid normal" $ \loaded →
    forM_ loaded $ \(key, texels) → do
      ByteString.length texels `shouldBe` 4 * 96 * 64
      [ (key, i, j, a)
        | (i, j) ← allTexelCoordinates
        , let (r, g, b, a) = texel texels i j
        , a `notElem` [0, 255] || (a == 255 && not (opaqueNormalValid (fromIntegral r, fromIntegral g, fromIntegral b)))
        ]
        `shouldBe` []
      canvasProblems texels `shouldBe` []

  it "match, at every texel of every ordinary map, the frontmost facet the reference finds and its hand-stated normal bytes" $ \loaded →
    forM_ [1 .. 15] $ \mask → do
      let texels = mapOf loaded Ordinary mask
          table = refOrdinary mask
          mismatches =
            [ (mask, i, j, texel texels i j, expected)
            | (i, j) ← allTexelCoordinates
            , let expected = maybe clear (bytesOf . refFacet) (fromMaybe Nothing (Map.lookup (i, j) table))
            , texel texels i j /= expected
            ]
      take 3 mismatches `shouldBe` []

  it "have no texel centre on a facet, ridge, crease, wall or silhouette edge: every ray strictly misses or crosses one facet's interior" $ \_ →
    forM_ [1 .. 15] $ \mask →
      forM_ (Map.toList (refOrdinary mask)) $ \((i, j), hit) →
        case hit of
          Nothing → pure ()
          Just h → do
            (mask, i, j, refTight h) `shouldBe` (mask, i, j, 1)
            fst (refSpan h) < snd (refSpan h) `shouldBe` True

  it "leave the zero-volume corner opposite a single high corner clear: no opaque texel where the mask's own flat triangle projects alone" $ \loaded → do
    let opaqueAt mask = [(i, j) | (i, j) ← allTexelCoordinates, let (_, _, _, a) = texel (mapOf loaded Ordinary mask) i j, a == 255]
    -- The cut opposite the north-west corner projects to the line v = 52, and the one opposite the south-east to v = 28.
    [p | p@(_, j) ← opaqueAt 1, j >= 52] `shouldBe` []
    [p | p@(_, j) ← opaqueAt 4, j < 28] `shouldBe` []
    -- The cut opposite the north-east corner projects to the vertical u = 24, and the one opposite the south-west to u = 72.
    [p | p@(i, _) ← opaqueAt 2, i < 24] `shouldBe` []
    [p | p@(i, _) ← opaqueAt 8, i >= 72] `shouldBe` []
    forM_ [1, 2, 4, 8] $ \mask → opaqueAt mask `shouldSatisfy` (not . null)

  it "show the level diamond, the four corner planes and the walls of the opposite-high masks 5 and 10, each plane's own normal" $ \loaded → do
    -- The two masks show the same five top normals at different corners, and both walls.
    let faces = sort [(128, 128, 255), (201, 201, 201), (55, 55, 201), (201, 55, 201), (55, 201, 201), (255, 128, 128), (128, 255, 128)]
    forM_ [5, 10] $ \mask → coloursOf (mapOf loaded Ordinary mask) `shouldBe` faces

  it "draw mask 15 as the whole cube, distinct from every partial mask" $ \loaded → do
    let full = mapOf loaded Ordinary 15
    coloursOf full `shouldBe` sort [(128, 128, 255), (255, 128, 128), (128, 255, 128)]
    forM_ [1 .. 14] $ \mask → do
      mapOf loaded Ordinary mask `shouldNotBe` full
      -- A partial mask never draws beyond the full block's silhouette.
      opaqueCount (mapOf loaded Ordinary mask) `shouldSatisfy` (<= opaqueCount full)

-- ---------------------------------------------------------------------------
-- The mixed pairs

mixedSpec ∷ SpecWith Loaded
mixedSpec = describe "the mixed known-solid and cover maps" $ do
  it "match the independent reference of the solid-plus-cover cube at every texel" $ \loaded →
    forM_ [1 .. 14] $ \mask → do
      let known = mapOf loaded KnownPart mask
          fog = mapOf loaded FogPart mask
          table = refMixedAt mask
          expectKnown (RefKnown f) = bytesOf f
          expectKnown _ = clear
          expectFog (RefFog f) = bytesOf f
          expectFog _ = clear
      take 3 [(mask, i, j) | (i, j) ← allTexelCoordinates, let r = fromMaybe RefClear (Map.lookup (i, j) table), texel known i j /= expectKnown r || texel fog i j /= expectFog r] `shouldBe` []

  it "have disjoint alpha masks whose union is the full-cell cover, mask 15's map, at every texel" $ \loaded → do
    let full = mapOf loaded Ordinary 15
    forM_ [1 .. 14] $ \mask → do
      let known = mapOf loaded KnownPart mask
          fog = mapOf loaded FogPart mask
          alpha t i j = let (_, _, _, a) = texel t i j in a
      [(mask, i, j) | (i, j) ← allTexelCoordinates, alpha known i j == 255, alpha fog i j == 255] `shouldBe` []
      [(mask, i, j) | (i, j) ← allTexelCoordinates, max (alpha known i j) (alpha fog i j) /= alpha full i j] `shouldBe` []

  it "carry only the block's facet normals, the cover's own, and show the known solid only where the ordinary map is opaque" $ \loaded →
    forM_ [1 .. 14] $ \mask → do
      let known = mapOf loaded KnownPart mask
          fog = mapOf loaded FogPart mask
          ordinary = mapOf loaded Ordinary mask
          block = [(128, 128, 255), (255, 128, 128), (128, 255, 128)]
          alphaOf t i j = let (_, _, _, a) = texel t i j in a
      coloursOf known `shouldSatisfy` all (`elem` block)
      coloursOf fog `shouldSatisfy` all (`elem` block)
      -- A known texel is a texel of the solid itself, so the ordinary map is opaque there.
      [(mask, i, j) | (i, j) ← allTexelCoordinates, alphaOf known i j == 255, alphaOf ordinary i j /= 255] `shouldBe` []

  it "have an empty known part and a cover equal to mask 15's map for the north-west bank, whose walls have no volume; every other partial mask shows both" $ \loaded → do
    opaqueCount (mapOf loaded KnownPart 1) `shouldBe` 0
    mapOf loaded FogPart 1 `shouldBe` mapOf loaded Ordinary 15
    forM_ [2 .. 14] $ \mask → do
      opaqueCount (mapOf loaded KnownPart mask) `shouldSatisfy` (> 0)
      opaqueCount (mapOf loaded FogPart mask) `shouldSatisfy` (> 0)

-- ---------------------------------------------------------------------------
-- Normals

normalsSpec ∷ SpecWith Loaded
normalsSpec = describe "the encoded normals" $ do
  it "encode the stated actual orientations: flat-up (128,128,255), the west-facing ramp (38,128,218) decoding to (-1,0,1)/sqrt 2, the corner planes and the cardinal walls" $ \_ → do
    expectedBytes (RefTop (0, 0)) `shouldBe` (128, 128, 255)
    expectedBytes (RefTop (1, 0)) `shouldBe` (38, 128, 218)
    expectedBytes (RefTop (-1, -1)) `shouldBe` (201, 201, 201)
    case decodeNormal (38, 128, 218) of
      Just (x, y, z) → do
        abs (x + sqrt 0.5) < 1e-12 `shouldBe` True
        y `shouldBe` 0
        abs (z - sqrt 0.5) < 1e-12 `shouldBe` True
      Nothing → expectationFailure "the ramp bytes decode to no vector"
    decodeNormal (128, 128, 128) `shouldBe` Nothing
    -- Every hand-stated byte triple decodes to its facet's exact unit normal, within the quantization of the profile.
    forM_ ([RefTop (a, b) | a ← [-1, 0, 1], b ← [-1, 0, 1]] <> [RefTop (a, b) | a ← [-1 / 2, 1 / 2], b ← [-1 / 2, 1 / 2]] <> [RefWallEast, RefWallSouth]) $ \facet → do
      let (a, b, c) = refNormal facet
          len = sqrt (fromRational (a * a + b * b + c * c)) ∷ Double
          (r, g, bl) = expectedBytes facet
      case decodeNormal (fromIntegral r, fromIntegral g, fromIntegral bl) of
        Just (x, y, z) → do
          abs (x - fromRational a / len) < 1e-2 `shouldBe` True
          abs (y - fromRational b / len) < 1e-2 `shouldBe` True
          abs (z - fromRational c / len) < 1e-2 `shouldBe` True
        Nothing → expectationFailure ("undecodable " <> show facet)

  it "carry exactly the facets each catalog mask's solid shows, with no averaged or smoothed colour" $ \loaded → do
    let e = (255, 128, 128)
        s = (128, 255, 128)
        up = (128, 128, 255)
    coloursOf (mapOf loaded Ordinary 15) `shouldBe` sort [up, e, s]
    -- A north-west bank shows its four sloped faces only, the corner's own, the diamond's and one along each
    -- raised side; its east and south walls have no volume.
    coloursOf (mapOf loaded Ordinary 1) `shouldBe` sort [(201, 201, 201), (180, 180, 232), (218, 128, 218), (128, 218, 218)]
    -- A north edge raised: the plane z = 1 - y (normal (0,1,1)) and the east wall.
    coloursOf (mapOf loaded Ordinary 3) `shouldBe` sort [(128, 218, 218), e]
    -- A north-west corner lowered: the level corner opposite it, the corner's own plane z = x + y (normal
    -- (-1,-1,1)), the diamond (normal (-1,-1,2)), one plane along each lowered side and both walls.
    coloursOf (mapOf loaded Ordinary 14) `shouldBe` sort [up, (55, 55, 201), (76, 76, 232), (38, 128, 218), (128, 38, 218), e, s]

  it "keep the same world-fixed surface under all four facings: back-rotated, the top normals of a view are those of the world mask" $ \loaded →
    forM_ allViewFacings $ \facing → forM_ [1 .. 15] $ \world → do
      let entry = lookupAt facing (maskNo world)
          view = maskValue (lookupView entry)
          tops mask = nub [(r - 128, g - 128, b - 128) | (i, j) ← allTexelCoordinates, let (r, g, b, a) = texel (mapOf loaded Ordinary mask) i j, a == 255, b > 128]
          back (x, y, z) =
            let turnsBack = (4 - facingTurnsExpected facing) `mod` 4
                (x', y') = iterate (\(a, c) → (negate c, a)) (x, y) !! turnsBack
             in (x', y', z)
      sort (nub (map back (tops view))) `shouldBe` sort (tops world)

-- ---------------------------------------------------------------------------
-- The tie rule

-- | Whether a facet the baker found is one the reference says holds the point.
sameFacet ∷ Facet → RefFacet → Bool
sameFacet (Facet kind (V3 a b c)) facet = refNormal facet == (a, b, c) && kindOf facet == kind
  where
    kindOf (RefTop _) = TopFace
    kindOf RefWallEast = WallFace East
    kindOf RefWallSouth = WallFace South
    kindOf RefWallNorth = WallFace North
    kindOf RefWallWest = WallFace West
    kindOf RefBottom = BottomFace

-- | Canvas positions of the lattice @{0, 1/4, 1/2, 3/4, 1}^3@ of every unit-cell
-- point: vertices, edge and facet midpoints, points of the cuts and boundary points.
latticeCanvas ∷ [(Rational, Rational)]
latticeCanvas =
  nub
    [ (48 + 48 * (x - y), 16 + 24 * (x + y) - 16 * z)
    | x ← steps
    , y ← steps
    , z ← steps
    ]
  where
    steps = [0, 1 / 4, 1 / 2, 3 / 4, 1]

tieSpec ∷ Spec
tieSpec = describe "the closed-solid shared-edge and facet tie rule" $ do
  it "gives the baker, at every lattice boundary and interior point, a facet the independent reference says holds the point, for ordinary maps" $
    forM_ [1 .. 15] $ \mask → do
      let disagreements =
            [ (mask, point, found, expected)
            | point ← latticeCanvas
            , let found = ordinaryAt (maskNo mask) point
            , let expected = refFrontmost mask point
            , not (agrees found expected)
            ]
          -- Where the reference finds a point only on the zero-volume part, it finds nothing, and so does the baker.
          agrees Clear Nothing = True
          agrees (Surface facet) (Just ref) = any (sameFacet facet) (refFacets ref)
          agrees _ _ = False
      take 3 disagreements `shouldBe` []
      -- Not vacuous: boundary points where more than one facet holds the point, or the line only touches.
      let ties = [() | point ← latticeCanvas, Just hit ← [refFrontmost mask point], refTight hit > 1]
      length ties `shouldSatisfy` (> 10)

  it "gives the baker and the independent reference the same known/cover part at every lattice point, for mixed pairs" $
    forM_ [1 .. 14] $ \mask → do
      let disagreements =
            [ (mask, point, found, expected)
            | point ← latticeCanvas
            , let found = mixedAt (maskNo mask) point
            , let expected = refMixed mask point
            , not (agrees point found expected)
            ]
          agrees _ MixedClear RefClear = True
          agrees point (MixedKnown f) (RefKnown _) = held point f
          agrees point (MixedFog f) (RefFog _) = held point f
          agrees _ _ _ = False
          held point f = any (sameFacet f) (refCubeFacets point)
      take 3 disagreements `shouldBe` []

  it "resolves hand-stated shared edges: the nearest bottom corner of the block to its first wall, a top and wall edge to the top, and a touched solid edge to the closed solid" $ do
    let at (x, y, z) = (48 + 48 * (x - y), 16 + 24 * (x + y) - 16 * z) ∷ (Rational, Rational)
    -- The block's nearest bottom corner is touched by the line alone; the walls precede the base, East first.
    case ordinaryAt (maskNo 15) (at (1, 1, 0)) of
      Surface found → sameFacet found RefWallEast `shouldBe` True
      Clear → expectationFailure "the baker found nothing"
    -- The flat top meets the south wall along an edge: the top.
    case ordinaryAt (maskNo 15) (at (1 / 2, 1, 1)) of
      Surface found → sameFacet found (RefTop (0, 0)) `shouldBe` True
      Clear → expectationFailure "the baker found nothing"
    -- Mixed east-high (mask 6, h = x): the solid's south wall at (1/2, 1, 1/2) lies on its top's edge; the closed solid owns it.
    mixedAt (maskNo 6) (at (1 / 2, 1, 1 / 2)) `shouldSatisfy` isKnown
    refMixed 6 (at (1 / 2, 1, 1 / 2)) `shouldSatisfy` isRefKnown
    -- Just above it, the cover.
    mixedAt (maskNo 6) (at (1 / 2, 1, 3 / 4)) `shouldSatisfy` isFog
    refMixed 6 (at (1 / 2, 1, 3 / 4)) `shouldSatisfy` isRefFog
  where
    isKnown (MixedKnown _) = True
    isKnown _ = False
    isFog (MixedFog _) = True
    isFog _ = False
    isRefKnown (RefKnown _) = True
    isRefKnown _ = False
    isRefFog (RefFog _) = True
    isRefFog _ = False

-- ---------------------------------------------------------------------------
-- Joined cells

-- | A scene of cells at view-frame offsets, each a catalog mask in the view
-- frame at level 0.
type Scene = [((Int, Int), Int)]

-- | The scene's canvas pixels, painted far to near by the exact key
-- @(x + y, x, y)@ with the committed ordinary maps, against the frontmost
-- point of the cells' solids themselves.
paintedAgainstTruth ∷ Loaded → Scene → [((Int, Int), (Int, Int, Int, Int), (Int, Int, Int, Int))]
paintedAgainstTruth loaded scene =
  [ ((u, v), painted, truth)
  | v ← [minV .. maxV]
  , u ← [minU .. maxU]
  , let painted = foldl (paint u v) clear (sortOn key scene)
  , let truth = frontmost u v
  , painted /= truth
  ]
  where
    key ((x, y), _) = (x + y, x, y)
    origin (x, y) = (48 * (x - y), 24 * (x + y))
    minU = minimum [fst (origin p) | (p, _) ← scene]
    maxU = maximum [fst (origin p) + 95 | (p, _) ← scene]
    minV = minimum [snd (origin p) | (p, _) ← scene]
    maxV = maximum [snd (origin p) + 63 | (p, _) ← scene]
    local p u v = (u - fst (origin p), v - snd (origin p))
    inside (i, j) = i >= 0 && i < 96 && j >= 0 && j < 64
    paint u v below (p, mask) =
      let (i, j) = local p u v
          t = texel (mapOf loaded Ordinary mask) i j
       in if inside (i, j) && (\(_, _, _, a) → a == 255) t then t else below
    -- The truth: for each cell whose canvas covers the pixel, the reference's frontmost
    -- point of that cell's solid; the highest height along the shared line is nearest the camera.
    frontmost u v =
      case sortOn (negate . fst)
        [ (z, bytesOf (refFacet h))
        | (p, mask) ← scene
        , let (i, j) = local p u v
        , inside (i, j)
        , Just h ← [fromMaybe Nothing (Map.lookup (i, j) (refOrdinary mask))]
        , let (_, _, z) = refPoint h
        ] of
        (_, bytes) : _ → bytes
        [] → clear

joinedSpec ∷ SpecWith Loaded
joinedSpec = describe "joined cells composed by the planner's far-to-near key" $ do
  let scenes ∷ [(String, Scene)]
      scenes =
        [ ("a bank, a block and two opposite high corners side by side", [((0, 0), 1), ((1, 0), 15), ((2, 0), 5), ((0, 1), 3), ((1, 1), 14)])
        , ("opposing edges and the other diagonal forms", [((0, 0), 6), ((1, 0), 9), ((0, 1), 10), ((1, 1), 4), ((2, 1), 11)])
        ]
  forM_ scenes $ \(name, scene) →
    it ("paints " <> name <> " to the same frontmost surface as the solids' own geometry") $ \loaded →
      take 3 (paintedAgainstTruth loaded scene) `shouldBe` []

wallSpec ∷ SpecWith Loaded
wallSpec = describe "the camera-facing walls agree with the corners a mask raises" $ do
  it "show a wall in full exactly where both of its corners are raised, none where neither is, and some of it where one is" $ \loaded → do
    let wallCount t colour = length [() | (i, j) ← allTexelCoordinates, let (r, g, bl, a) = texel t i j, a == 255, (r, g, bl) == colour]
        fullEast = wallCount (mapOf loaded Ordinary 15) (255, 128, 128)
        fullSouth = wallCount (mapOf loaded Ordinary 15) (128, 255, 128)
        raised mask bit = mask `div` bit `mod` 2 == 1
        -- The east wall runs between the north-east (2) and south-east (4) corners, the south wall between
        -- the south-east (4) and south-west (8) corners. Nothing stands before a wall of the nearest sides,
        -- so its count is its whole area.
        expected full lo hi mask = case (raised mask lo, raised mask hi) of
          (True, True) → (== full)
          (False, False) → (== 0)
          _ → \n → n > 0 && n < full
    forM_ [1 .. 15] $ \mask → do
      let t = mapOf loaded Ordinary mask
      (mask, wallCount t (255, 128, 128)) `shouldSatisfy` (\(_, n) → expected fullEast 2 4 mask n)
      (mask, wallCount t (128, 255, 128)) `shouldSatisfy` (\(_, n) → expected fullSouth 4 8 mask n)

-- ---------------------------------------------------------------------------
-- Sampling, and colour against map coverage

-- | The NEUTRAL normalized sampling rule these map-asset examples use for the baked maps: @i = min (w - 1) (floor
-- (clamp u 0 1 * w))@, the asset-level reference (@sampleIndex@). The terrain material and picker sample with the
-- owner's 2026-11-09 Q-13 bias, @+ 1/128@ inside the floor, defined once in
-- "Hetoimasia.Terrain.Render2D.TexelRule"; these examples do not exercise that rule.
texelIndex ∷ Int → Rational → Int
texelIndex size u = min (size - 1) (floor (max 0 (min 1 u) * fromIntegral size))

samplingSpec ∷ Spec
samplingSpec = describe "downstream sampling, colour coverage and the cover colour" $ do
  it "uses nearest, clamp-to-edge selection with the higher index at an interior boundary and the last texel at the outer edge" $ do
    map (texelIndex 96) [0, 1 / 96, 1 / 192, 95 / 96, 1, -1 / 2, 2, 1 / 96 - 1 / 100000] `shouldBe` [0, 1, 0, 95, 95, 0, 95, 0]
    map (texelIndex 64) [0, 1 / 64, 63 / 64, 1, 3] `shouldBe` [0, 1, 63, 63, 63]

  it "multiplies colour alpha by map alpha and keeps a texel at a product of at least one half, which for binary alpha is the AND" $ do
    let survives colourAlpha mapAlpha = (fromIntegral colourAlpha / 255 * fromIntegral mapAlpha / 255 ∷ Double) >= 0.5
    [survives c m | c ← [0, 255 ∷ Int], m ← [0, 255 ∷ Int]] `shouldBe` [False, False, False, True]

  it "keeps colour holes and map holes independent: a synthetic colour hole removes coverage the map keeps, and a map hole removes coverage the colour keeps" $ do
    let mapAlpha = [255, 255, 0, 0] ∷ [Int]
        colourAlpha = [255, 0, 255, 0] ∷ [Int]
        covered = zipWith (\c m → c == 255 && m == 255) colourAlpha mapAlpha
    covered `shouldBe` [True, False, False, False]

  it "leaves the imported loam, granite and blank bytes untouched and has every map inside the loam, so the product equals the cutout (the art is a superset by 96 edge texels)" $ do
    loam ← loadPlain (texturesDirectory </> "loam.png")
    flat ← loadMap (MapKey Ordinary (maskNo 15))
    forM_ catalogKeys $ \key → do
      texels ← loadMap key
      [ (key, i, j)
        | (i, j) ← allTexelCoordinates
        , let (_, _, _, m) = texel texels i j
        , let (_, _, _, c) = texel loam i j
        , m == 255 && c /= 255
        ]
        `shouldBe` []
    length [() | (i, j) ← allTexelCoordinates, let (_, _, _, c) = texel loam i j, let (_, _, _, m) = texel flat i j, c == 255, m == 0] `shouldBe` 96

  it "covers every texel assigned to fog with the imported blank's opaque (66,63,64), unresized and unthresholded" $ do
    blankBytes ← loadFile (texturesDirectory </> "blanktexture.png")
    sha256Hex blankBytes `shouldBe` "c747223e0f788c942d1e8699735ac4a26a011599b6442c707b91c29f42f2f90e"
    blank ← decodeTexels "blanktexture.png" blankBytes
    forM_ ([MapKey Ordinary (maskNo 15)] <> [MapKey FogPart (maskNo n) | n ← [1 .. 14]]) $ \key → do
      texels ← loadMap key
      [ (key, i, j, texel blank i j)
        | (i, j) ← allTexelCoordinates
        , let (_, _, _, m) = texel texels i j
        , m == 255
        , texel blank i j /= (66, 63, 64, 255)
        ]
        `shouldBe` []

  it "preserves raw intermediate normal bytes through the pinned encoder, and refuses the legacy face-weight (0,255,0) as a normal" $ do
    let sample = ByteString.pack (concat (replicate (96 * 64) [38, 128, 218, 255]))
    case decodeRgba (encodeRgba 96 64 sample) of
      Right (96, 64, back) → back `shouldBe` sample
      other → expectationFailure ("the PNG round trip failed: " <> show (fmap (\(w, h, _) → (w, h)) other))
    opaqueNormalValid (0, 255, 0) `shouldBe` False
    legacyE ← loadPlain (referenceMaskPath "isoface_slope_e.png")
    texel legacyE 48 2 `shouldBe` (0, 255, 0, 255)
    canvasProblems legacyE `shouldSatisfy` (not . null)
    forM_ [0 .. 15] $ \legacyIdentity → do
      let name = legacyFile legacyIdentity
      legacy ← loadPlain (referenceMaskPath name)
      canvasProblems legacy `shouldSatisfy` (not . null)

-- | A retained reference mask, by file name, relative to the repository root.
referenceMaskPath ∷ FilePath → FilePath
referenceMaskPath name = fixtureDirectory </> "reference" </> "synarchy-3777d437" </> "facemap" </> name

legacyFile ∷ Int → FilePath
legacyFile 0 = "isoface.png"
legacyFile n = "isoface_slope_" <> (["n", "e", "ne", "s", "ns", "es", "nes", "w", "nw", "ew", "new", "sw", "nsw", "esw", "nesw"] !! (n - 1)) <> ".png"

-- ---------------------------------------------------------------------------
-- The generator

copyCatalog ∷ FilePath → IO ()
copyCatalog destination = do
  source ← findUpwards catalogDirectory
  createDirectoryIfMissing True destination
  names ← listDirectory source
  forM_ names $ \name → copyFile (source </> name) (destination </> name)

sampleDirectory ∷ IO FilePath
sampleDirectory = findUpwards fixtureDirectory

readAll ∷ FilePath → IO [(FilePath, ByteString.ByteString)]
readAll directory = do
  names ← sort <$> listDirectory directory
  forM names $ \name → (,) name <$> ByteString.readFile (directory </> name)

generatorSpec ∷ Spec
generatorSpec = describe "the generator" $ do
  it "passes its read-only check against the committed catalog from the fixture directory it is told, and rewrites nothing" $ do
    committed ← findUpwards catalogDirectory
    filesBefore ← readAll committed
    fixtures ← sampleDirectory
    outcome ← runCli ["--check", "--fixtures", fixtures]
    outcomeExit outcome `shouldBe` 0
    filesAfter ← readAll committed
    filesAfter `shouldBe` filesBefore

  it "regenerates, in two independent temporary runs, identical files that equal the committed catalog byte for byte" $
    withSystemTempDirectory "tra14-a" $ \first → withSystemTempDirectory "tra14-b" $ \second → do
      sample ← sampleDirectory
      one ← runCli ["--output", first, "--fixtures", sample]
      two' ← runCli ["--output", second, "--fixtures", sample]
      outcomeExit one `shouldBe` 0
      outcomeExit two' `shouldBe` 0
      a ← readAll first
      b ← readAll second
      a `shouldBe` b
      committed ← findUpwards catalogDirectory >>= readAll
      a `shouldBe` committed
      length a `shouldBe` 44
      -- The reports differ only in the first line, which names each run's own directory.
      drop 1 (outcomeOut one) `shouldBe` drop 1 (outcomeOut two')

  it "writes evidence sheets whose every title line fits inside its canvas, deterministically" $ do
    sample ← sampleDirectory
    loaded ← loadInputs sample
    case loaded of
      Left problems → expectationFailure (unlines problems)
      Right inputs → do
        let files = evidenceFiles inputs
            width name = case lookup name files >>= either (const Nothing) (\(w, _, _) → Just w) . decodeRgba of
              Just w → w
              Nothing → -1
        forM_ [(FaceSouth, "south"), (FaceWest, "west"), (FaceNorth, "north"), (FaceEast, "east")] $ \(facing, name) → do
          forM_ [(NormalsView, "normals"), (ArtView, "art")] $ \(view, suffix) → do
            let titles = joinedTitleLines facing view
                imageWidth = width ("joined-" <> name <> "-" <> suffix <> ".png")
            imageWidth `shouldSatisfy` (>= 16 + maximum (map (textWidth 2) titles))
          width ("comparison-" <> name <> ".png") `shouldSatisfy` (>= 16 + textWidth 2 ("CPU GENERATED IMAGE EVIDENCE - NOT AN ENGINE SCREENSHOT - FACING " <> map toUpper name <> " - terrain-mapgen/3"))
        map fst files `shouldSatisfy` ("evidence-index.json" `elem`)
        evidenceFiles inputs `shouldBe` files

  it "refuses every mode that is not told its input directory, with the usage status and a line naming --fixtures, and reads and writes nothing" $
    withSystemTempDirectory "tra33-refusal" $ \scratch → do
      forM_
        [ ["--check"]
        , ["--check", "--catalog", scratch]
        , ["--output", scratch </> "out"]
        , ["--evidence", scratch </> "evidence"]
        , ["--atlas-output", scratch </> "atlas"]
        , ["--check-atlases"]
        , ["--check-atlases", "--atlas-dir", scratch]
        ]
        $ \arguments → do
          outcome ← runCli arguments
          (arguments, outcomeExit outcome, outcomeOut outcome) `shouldBe` (arguments, 2, [])
          (arguments, any ("--fixtures" `isInfixOf'`) (outcomeErr outcome)) `shouldBe` (arguments, True)
      listDirectory scratch >>= (`shouldBe` [])

  it "refuses an empty --fixtures argument as it refuses a missing one, so an unset shell variable never names the working directory" $ do
    outcome ← runCli ["--check", "--fixtures", ""]
    (outcomeExit outcome, outcomeOut outcome) `shouldBe` (2, [])
    any ("--fixtures" `isInfixOf'`) (outcomeErr outcome) `shouldBe` True

  it "refuses usage it cannot satisfy, with each reason named: no mode, two modes and an unknown argument" $ do
    fixtures ← sampleDirectory
    let refusedWith needle arguments = do
          outcome ← runCli arguments
          (arguments, outcomeExit outcome, any (needle `isInfixOf'`) (outcomeErr outcome)) `shouldBe` (arguments, 2, True)
    refusedWith "give exactly one of" ["--fixtures", fixtures]
    refusedWith "give exactly one of" ["--check", "--output", "x", "--fixtures", fixtures]
    refusedWith "unknown argument: --frobnicate" ["--frobnicate", "--fixtures", fixtures]

  it "detects, by identity and path and without rewriting, a changed map, a missing map, an unexpected file and a changed manifest entry" $
    withSystemTempDirectory "tra14-check" $ \directory → do
      sample ← sampleDirectory
      copyCatalog directory
      -- A changed map: one shape's PNG swapped for another's.
      swapped ← ByteString.readFile (directory </> "corner_03_nw_ne.png")
      ByteString.writeFile (directory </> "corner_05_nw_se.png") swapped
      -- A missing map.
      removeFile (directory </> "corner_09_nw_sw.png")
      -- An unexpected file.
      ByteString.writeFile (directory </> "corner_99_extra.png") (ByteString.pack [1, 2, 3])
      -- A changed manifest entry.
      manifest ← ByteString.readFile (directory </> "manifest.json")
      ByteString.writeFile (directory </> "manifest.json") (replaceBytes "\"id\": \"corner.03\"" "\"id\": \"corner.33\"" manifest)
      filesBefore ← readAll directory
      outcome ← runCli ["--check", "--catalog", directory, "--fixtures", sample]
      outcomeExit outcome `shouldBe` 1
      let report = unlines (outcomeErr outcome)
      report `shouldContain` "changed: corner_05_nw_se.png"
      report `shouldContain` "missing: corner_09_nw_sw.png"
      report `shouldContain` "unexpected: corner_99_extra.png"
      report `shouldContain` "changed: manifest.json"
      report `shouldContain` "corner.33"
      filesAfter ← readAll directory
      filesAfter `shouldBe` filesBefore

  it "reports an invalid alpha, an invalid normal and a wrong length as problems, and a changed texel as a changed file" $
    withSystemTempDirectory "tra14-fixture" $ \directory → do
      sample ← sampleDirectory
      copyCatalog directory
      good ← loadMap (MapKey Ordinary (maskNo 8))
      let at i j = 4 * (j * 96 + i)
          setTexel i j rgba = ByteString.concat [ByteString.take (at i j) good, ByteString.pack rgba, ByteString.drop (at i j + 4) good]
          -- (50, 40) is opaque in the south-west bank's map.
          zeroChannel = setTexel 50 40 [0, 128, 218, 255]
          halfAlpha = setTexel 50 40 [38, 128, 218, 128]
          zeroVector = setTexel 50 40 [128, 128, 128, 255]
      canvasProblems good `shouldBe` []
      canvasProblems zeroChannel `shouldBe` [InvalidNormal 50 40 (0, 128, 218)]
      canvasProblems halfAlpha `shouldBe` [NonBinaryAlpha 50 40 128]
      canvasProblems zeroVector `shouldSatisfy` (not . null)
      canvasProblems (ByteString.drop 4 good) `shouldBe` [WrongLength (4 * 96 * 64 - 4)]
      -- A transparent texel's RGB is ignored.
      canvasProblems (setTexel 0 0 [9, 9, 9, 0]) `shouldBe` []
      -- The same fixture as a committed file is a changed file.
      ByteString.writeFile (directory </> "corner_08_sw.png") (encodeRgba 96 64 zeroChannel)
      outcome ← runCli ["--check", "--catalog", directory, "--fixtures", sample]
      outcomeExit outcome `shouldBe` 1
      unlines (outcomeErr outcome) `shouldContain` "changed: corner_08_sw.png"

  it "refuses an input that is missing or has another hash, naming it, and writes nothing" $
    withSystemTempDirectory "tra14-inputs" $ \directory → do
      outcome ← runCli ["--check", "--fixtures", directory]
      outcomeExit outcome `shouldBe` 1
      unlines (outcomeErr outcome) `shouldContain` "missing input"
      sample ← sampleDirectory
      copyTree sample directory
      removeFile (directory </> "content" </> "textures" </> "blanktexture.png")
      ByteString.writeFile (directory </> "content" </> "textures" </> "loam.png") (ByteString.pack [0])
      second ← runCli ["--check", "--fixtures", directory]
      outcomeExit second `shouldBe` 1
      unlines (outcomeErr second) `shouldContain` "blanktexture.png"
      unlines (outcomeErr second) `shouldContain` "loam.png has SHA-256"
      loaded ← loadInputs directory
      either length (const 0) loaded `shouldBe` 2

  it "compares file sets by name: a regenerated set and itself differ nowhere, and any one change is exactly one discrepancy" $ do
    sample ← sampleDirectory
    loaded ← loadInputs sample
    case loaded of
      Left problems → expectationFailure (unlines problems)
      Right inputs → do
        let files = generate inputs
        compareCatalog files files `shouldBe` []
        let changed = [(n, if n == "corner_15_nw_ne_se_sw.png" then ByteString.pack [0] else b) | (n, b) ← files]
        map describeDiscrepancy (compareCatalog files changed) `shouldSatisfy` all (\d → "corner_15_nw_ne_se_sw.png" `isInfixOf'` d)
        compareCatalog files (drop 1 files) `shouldSatisfy` (\ds → length ds == 1 && all isMissing ds)
  where
    isMissing (Missing _) = True
    isMissing _ = False

isInfixOf' ∷ String → String → Bool
isInfixOf' needle haystack = any (\n → take (length needle) (drop n haystack) == needle) [0 .. length haystack - length needle]

replaceBytes ∷ String → String → ByteString.ByteString → ByteString.ByteString
replaceBytes from to bytes = ByteString.pack (map (fromIntegral . fromEnum) (go (map (toEnum . fromIntegral) (ByteString.unpack bytes))))
  where
    go [] = []
    go text@(c : rest)
      | take (length from) text == from = to <> go (drop (length from) text)
      | otherwise = c : go rest

copyTree ∷ FilePath → FilePath → IO ()
copyTree source destination = do
  createDirectoryIfMissing True destination
  names ← listDirectory source
  forM_ names $ \name → do
    isFile ← doesFileExist (source </> name)
    if isFile then copyFile (source </> name) (destination </> name) else copyTree (source </> name) (destination </> name)

-- ---------------------------------------------------------------------------
-- Provenance and the manifest

provenanceSpec ∷ Spec
provenanceSpec = describe "the manifest and provenance record" $ do
  it "lists every authored map with its dimensions, role, SHA-256 and opaque count, the bound, the profile and the rotated lookup" $ do
    manifest ← loadFile (catalogDirectory </> "manifest.json") >>= parseOrFail
    (field "profile" manifest, field "kind" manifest, field "coverage" manifest) `shouldBe` (Just (JString "unit-normal-rgb-v1"), Just (JString "data"), Just (JString "binary"))
    field "bound" manifest `shouldBe` Just (JNumber 43)
    entries ← case field "maps" manifest of
      Just (JArray es) → pure es
      _ → expectationFailure "no maps" >> pure []
    length entries `shouldBe` 43
    forM_ (zip catalogKeys entries) $ \(key, entry) → do
      bytes ← loadFile (catalogDirectory </> mapFileName key)
      texels ← decodeTexels (mapFileName key) bytes
      field "id" entry `shouldBe` Just (JString (mapIdentifier key))
      field "path" entry `shouldBe` Just (JString (mapFileName key))
      field "sha256" entry `shouldBe` Just (JString (sha256Hex bytes))
      field "width" entry `shouldBe` Just (JNumber 96)
      field "height" entry `shouldBe` Just (JNumber 64)
      field "mask" entry `shouldBe` Just (JNumber (toInteger (cornerMaskValue (mapMask key))))
      field "opaqueTexels" entry `shouldBe` Just (JNumber (toInteger (length [() | (i, j) ← allTexelCoordinates, let (_, _, _, a) = texel texels i j, a == 255])))
    lookups ← case field "lookup" manifest of
      Just (JArray ls) → pure ls
      _ → expectationFailure "no lookup" >> pure []
    length lookups `shouldBe` 60
    forM_ (zip [(f, w) | f ← [("south", FaceSouth), ("west", FaceWest), ("north", FaceNorth), ("east", FaceEast)], w ← [1 .. 15 ∷ Int]] lookups) $ \(((name, facing), world), entry) → do
      let view = expectedView facing world
      field "facing" entry `shouldBe` Just (JString name)
      field "world" entry `shouldBe` Just (JNumber (toInteger world))
      field "view" entry `shouldBe` Just (JNumber (toInteger view))
      field "ordinary" entry `shouldBe` Just (JString ("corner." <> two view))
      field "known" entry `shouldBe` (if view == 15 then Nothing else Just (JString ("corner." <> two view <> ".known")))
      field "fog" entry `shouldBe` (if view == 15 then Nothing else Just (JString ("corner." <> two view <> ".fog")))
      field "fullFog" entry `shouldBe` Just (JString "corner.15")

  it "groups maps that share bytes, so deduplication never loses an authored identity" $ do
    manifest ← loadFile (catalogDirectory </> "manifest.json") >>= parseOrFail
    digests ← forM catalogKeys $ \key → (\b → (sha256Hex b, mapIdentifier key)) <$> loadFile (catalogDirectory </> mapFileName key)
    let groups = [(d, [i | (d', i) ← digests, d' == d]) | d ← nub (map fst digests), length [() | (d', _) ← digests, d' == d] > 1]
    case field "sharedBytes" manifest of
      Just (JArray listed) →
        sort [(h, [i | JString i ← is]) | l ← listed, Just (JString h) ← [field "sha256" l], Just (JArray is) ← [field "maps" l]] `shouldBe` sort groups
      _ → expectationFailure "no sharedBytes"
    -- The cover of the one mask with no known part is the full cover, as one shared group.
    concatMap snd groups `shouldSatisfy` (\ids → all (`elem` ids) ["corner.01.fog", "corner.15"])

  it "records the unchanged loam and granite, the imported blank, the sixteen reference-only masks and the generated maps, and resolves no reference mask as a normal map" $ do
    provenance ← loadFile (texturesDirectory </> "provenance.json") >>= parseOrFail
    manifestBytes ← loadFile (catalogDirectory </> "manifest.json")
    (field "assets" provenance >>= \a → case a of JArray es → Just (length es); _ → Nothing) `shouldBe` Just 2
    blankEntry ← maybe (expectationFailure "no importedBlank" >> pure (JObject [])) pure (field "importedBlank" provenance)
    field "sha256" blankEntry `shouldBe` Just (JString "c747223e0f788c942d1e8699735ac4a26a011599b6442c707b91c29f42f2f90e")
    field "sourcePath" blankEntry `shouldBe` Just (JString "assets/textures/utility/blanktexture.png")
    masks ← case field "referenceOnlyMasks" provenance >>= field "masks" of
      Just (JArray ms) → pure ms
      _ → expectationFailure "no reference masks" >> pure []
    length masks `shouldBe` 16
    forM_ masks $ \mask → case (field "destination" mask, field "sha256" mask, field "sourcePath" mask) of
      (Just (JString destination), Just (JString digest), Just (JString source)) → do
        bytes ← loadFixture destination
        sha256Hex bytes `shouldBe` digest
        (take (length "reference/") destination == "reference/") `shouldBe` True
        ("facemap/" `isInfixOf'` source) `shouldBe` True
        -- Reference only: the generated manifest never names it.
        (reverse (takeWhile (/= '/') (reverse destination)) `isInfixOf'` map (toEnum . fromIntegral) (ByteString.unpack manifestBytes)) `shouldBe` False
      other → expectationFailure ("malformed reference mask entry: " <> show other)
    (field "referenceOnlyMasks" provenance >>= field "label") `shouldSatisfy` maybe False (\l → case l of JString s → "not unit-normal-rgb-v1" `isInfixOf'` s; _ → False)
    (field "source" provenance >>= field "revision") `shouldBe` Just (JString "3777d437ea00e1302bf55162ad5693fee4879187")
    -- The structured record names the recipe and count the generated manifest does.
    generated ← maybe (expectationFailure "no generatedMaps" >> pure (JObject [])) pure (field "generatedMaps" provenance)
    generatedManifest ← parseOrFail manifestBytes
    field "recipe" generated `shouldBe` field "recipe" generatedManifest
    let recipeText = case field "recipe" generatedManifest of Just (JString r) → r; _ → ""
    recipeText `shouldSatisfy` (not . null)
    (field "kinds" provenance >>= field "generatedMaps") `shouldSatisfy` maybe False (\k → case k of JString t → recipeText `isInfixOf'` t; _ → False)
    field "note" generated `shouldSatisfy` maybe False (\n → case n of JString t → "43 maps" `isInfixOf'` t; _ → False)

  it "is 96 x 64 with binary alpha and the pinned opaque RGB, as colour art kept apart from the normal data" $ do
    blank ← loadPlain (texturesDirectory </> "blanktexture.png")
    forM_ allTexelCoordinates $ \(i, j) → do
      let (r, g, b, a) = texel blank i j
      a `elem` [0, 255] `shouldBe` True
      when (a == 255) $ (r, g, b) `shouldBe` (66, 63, 64)
  where
    parseOrFail bytes = either (\e → expectationFailure e >> pure (JObject [])) pure (parseJson bytes)
