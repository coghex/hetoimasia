-- | The CPU evidence sheets of the generated catalog (TRA-14).
--
-- 'evidenceFiles' draws, from the regenerated catalog, labeled sheets and an
-- index, all deterministic bytes:
--
-- * @comparison-<facing>.png@: for every world corner mask at one facing, the
--   catalog's unit-normal map, its cutout over the unchanged loam artwork, and
--   the known solid (loam) with its cover (blank) side by side, with the mask's
--   name and the catalog mask the facing selects. Matched scale (2x, nearest).
-- * @joined-<facing>-normals.png@ and @joined-<facing>-art.png@: the fifteen
--   masks as one joined block of cells, drawn far to near by the exact key
--   @(viewX + viewY, viewX, viewY)@, as normals and as cutout loam.
-- * @evidence-index.json@: every file's SHA-256, the recipe, and for every mask
--   and facing the opaque texels of its ordinary map.
--
-- Every image is CPU generated-image evidence. None is an engine screenshot, a
-- shader output or GPU qualification, and no lighting is applied: the normal
-- images are the maps' own bytes.
--
-- State, ownership and lifetime: none beyond the directory 'writeEvidence' is
-- told to fill.
module Hetoimasia.Terrain.MapGen.Evidence
  ( writeEvidence
  , evidenceFiles
  , JoinedView (..)
  , joinedTitleLines
  , knownAndFogKeys
  , textWidth
  ) where

import Codec.Picture (Image, PixelRGBA8 (..), encodePng)
import Codec.Picture.Types (MutableImage, createMutableImage, freezeImage, mutableImageHeight, mutableImageWidth, writePixel)
import Control.Monad (forM_, when)
import Control.Monad.ST (ST, runST)
import Data.ByteString (ByteString)
import qualified Data.ByteString as ByteString
import qualified Data.ByteString.Lazy as Lazy
import Data.Char (toUpper)
import Data.List (find, sortOn)
import Data.Maybe (fromMaybe)
import Data.Word (Word8)
import Hetoimasia.Terrain.MapBake.Bake (canvasHeight, canvasWidth)
import Hetoimasia.Terrain.MapBake.Catalog (Lookup (..), MapKey, allLookups, facingName, mapBytes, maskName)
import Hetoimasia.Terrain.MapGen.Generate (inventory, recipeVersion)
import Hetoimasia.Terrain.MapGen.Inputs (ColourArt (..), Inputs (..), sha256Hex)
import Hetoimasia.Terrain.MapGen.Json (Json (..), renderJson)
import Hetoimasia.Terrain.Shape (ViewFacing, allViewFacings, cornerMaskValue, facingTurns, turnCount)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))

-- | Write every evidence file into the directory and return what to print.
writeEvidence ∷ Inputs → FilePath → IO [String]
writeEvidence inputs directory = do
  createDirectoryIfMissing True directory
  let files = evidenceFiles inputs
  forM_ files $ \(name, bytes) → ByteString.writeFile (directory </> name) bytes
  pure (("wrote " <> show (length files) <> " CPU generated-image evidence files to " <> directory) : inventory files)

-- | Every evidence file by name, images first, then the index.
evidenceFiles ∷ Inputs → [(FilePath, ByteString)]
evidenceFiles inputs = images <> [("evidence-index.json", renderJson (evidenceIndex images))]
  where
    images =
      [("comparison-" <> facingName facing <> ".png", png (comparisonSheet inputs facing)) | facing ← allViewFacings]
        <> concat
          [ [ ("joined-" <> facingName facing <> "-normals.png", png (joinedSheet inputs facing NormalsView))
            , ("joined-" <> facingName facing <> "-art.png", png (joinedSheet inputs facing ArtView))
            ]
          | facing ← allViewFacings
          ]
    png = Lazy.toStrict . encodePng

-- ---------------------------------------------------------------------------
-- Inputs as pixel sources

type Rgb = (Word8, Word8, Word8)

data Source = Source
  { sourceAlpha ∷ !(Int → Int → Word8)
  , sourceRgb ∷ !(Int → Int → Rgb)
  }

sourceOf ∷ ByteString → Source
sourceOf bytes = Source (\x y → at x y 3) (\x y → (at x y 0, at x y 1, at x y 2))
  where
    at x y channel = ByteString.index bytes (4 * (y * canvasWidth + x) + channel)

colourSource ∷ Inputs → String → Source
colourSource inputs name =
  sourceOf (fromMaybe ByteString.empty (fmap (\(_, _, texels) → texels) (find (\(art, _, _) → artName art == name) (inputColour inputs))))

mapSource ∷ MapKey → Source
mapSource key = sourceOf (fromMaybe (ByteString.replicate (4 * canvasWidth * canvasHeight) 0) (mapBytes key))

-- | The maps the known/fog composite of an entry shows: the pair of a partial mask, and for the full
-- block, which has no void, its ordinary map as the known part and no cover.
knownAndFogKeys ∷ Lookup → (MapKey, Maybe MapKey)
knownAndFogKeys entry = case lookupMixed entry of
  Just (known, fog) → (known, Just fog)
  Nothing → (lookupOrdinary entry, Nothing)

-- ---------------------------------------------------------------------------
-- A tiny canvas: a mutable RGBA image with rectangles, scaled sprites and text

type Canvas s = MutableImage s PixelRGBA8

background, ink, panel ∷ PixelRGBA8
background = PixelRGBA8 44 46 52 255
ink = PixelRGBA8 235 235 235 255
panel = PixelRGBA8 70 72 80 255

fillRect ∷ Canvas s → Int → Int → Int → Int → PixelRGBA8 → ST s ()
fillRect canvas x0 y0 w h colour =
  -- Clipped to the canvas: a pixel past the right edge would otherwise wrap into the next row.
  forM_ [max 0 y0 .. min (mutableImageHeight canvas) (y0 + h) - 1] $ \y →
    forM_ [max 0 x0 .. min (mutableImageWidth canvas) (x0 + w) - 1] $ \x → writePixel canvas x y colour

-- | A 96 × 64 sprite at a scale, written where the source says a texel exists.
sprite ∷ Canvas s → Int → Int → Int → (Int → Int → Maybe Rgb) → ST s ()
sprite canvas x0 y0 scale texel =
  forM_ [0 .. canvasHeight - 1] $ \y → forM_ [0 .. canvasWidth - 1] $ \x →
    case texel x y of
      Nothing → pure ()
      Just (r, g, b) →
        forM_ [0 .. scale - 1] $ \dy → forM_ [0 .. scale - 1] $ \dx →
          writePixel canvas (x0 + x * scale + dx) (y0 + y * scale + dy) (PixelRGBA8 r g b 255)

-- | The width in pixels 'text' needs for a string at a scale (four pixels of
-- advance per character at scale 1).
textWidth ∷ Int → String → Int
textWidth scale string = 4 * scale * length string

-- | Text in a 3 × 5 pixel face at an integer scale, upper-cased; characters the
-- face lacks draw as a box.
text ∷ Canvas s → Int → Int → Int → String → ST s ()
text canvas x0 y0 scale string =
  forM_ (zip [0 ..] string) $ \(n, character) →
    forM_ (zip [0 ..] (glyph (toUpper character))) $ \(row, bits) →
      forM_ (zip [0 ..] bits) $ \(column, on) →
        when on $
          fillRect canvas (x0 + (4 * n + column) * scale) (y0 + row * scale) scale scale ink

glyph ∷ Char → [[Bool]]
glyph character = map (map (== '#')) (fromMaybe box (lookup character glyphs))
  where
    box = ["###", "#.#", "#.#", "#.#", "###"]

glyphs ∷ [(Char, [String])]
glyphs =
  [ ('A', [".#.", "#.#", "###", "#.#", "#.#"])
  , ('B', ["##.", "#.#", "##.", "#.#", "##."])
  , ('C', [".##", "#..", "#..", "#..", ".##"])
  , ('D', ["##.", "#.#", "#.#", "#.#", "##."])
  , ('E', ["###", "#..", "##.", "#..", "###"])
  , ('F', ["###", "#..", "##.", "#..", "#.."])
  , ('G', [".##", "#..", "#.#", "#.#", ".##"])
  , ('H', ["#.#", "#.#", "###", "#.#", "#.#"])
  , ('I', ["###", ".#.", ".#.", ".#.", "###"])
  , ('J', ["..#", "..#", "..#", "#.#", ".#."])
  , ('K', ["#.#", "#.#", "##.", "#.#", "#.#"])
  , ('L', ["#..", "#..", "#..", "#..", "###"])
  , ('M', ["#.#", "###", "###", "#.#", "#.#"])
  , ('N', ["##.", "#.#", "#.#", "#.#", "#.#"])
  , ('O', [".#.", "#.#", "#.#", "#.#", ".#."])
  , ('P', ["##.", "#.#", "##.", "#..", "#.."])
  , ('Q', [".#.", "#.#", "#.#", "##.", ".##"])
  , ('R', ["##.", "#.#", "##.", "#.#", "#.#"])
  , ('S', [".##", "#..", ".#.", "..#", "##."])
  , ('T', ["###", ".#.", ".#.", ".#.", ".#."])
  , ('U', ["#.#", "#.#", "#.#", "#.#", "###"])
  , ('V', ["#.#", "#.#", "#.#", "#.#", ".#."])
  , ('W', ["#.#", "#.#", "###", "###", "#.#"])
  , ('X', ["#.#", "#.#", ".#.", "#.#", "#.#"])
  , ('Y', ["#.#", "#.#", ".#.", ".#.", ".#."])
  , ('Z', ["###", "..#", ".#.", "#..", "###"])
  , ('0', ["###", "#.#", "#.#", "#.#", "###"])
  , ('1', [".#.", "##.", ".#.", ".#.", "###"])
  , ('2', ["##.", "..#", ".#.", "#..", "###"])
  , ('3', ["##.", "..#", ".#.", "..#", "##."])
  , ('4', ["#.#", "#.#", "###", "..#", "..#"])
  , ('5', ["###", "#..", "##.", "..#", "##."])
  , ('6', [".##", "#..", "###", "#.#", "###"])
  , ('7', ["###", "..#", ".#.", ".#.", ".#."])
  , ('8', ["###", "#.#", "###", "#.#", "###"])
  , ('9', ["###", "#.#", "###", "..#", "##."])
  , (' ', ["...", "...", "...", "...", "..."])
  , ('-', ["...", "...", "###", "...", "..."])
  , ('.', ["...", "...", "...", "...", ".#."])
  , (':', ["...", ".#.", "...", ".#.", "..."])
  , ('/', ["..#", "..#", ".#.", "#..", "#.."])
  , ('(', [".#.", "#..", "#..", "#..", ".#."])
  , (')', [".#.", "..#", "..#", "..#", ".#."])
  , (',', ["...", "...", "...", ".#.", "#.."])
  , ('=', ["...", "###", "...", "###", "..."])
  , ('+', ["...", ".#.", "###", ".#.", "..."])
  , ('>', ["#..", ".#.", "..#", ".#.", "#.."])
  , ('/', ["..#", "..#", ".#.", "#..", "#.."])
  ]

-- ---------------------------------------------------------------------------
-- The comparison sheet

cell ∷ Int
cell = 2

spriteW, spriteH, margin, rowHeight, headerHeight, columns ∷ Int
spriteW = canvasWidth * cell
spriteH = canvasHeight * cell
margin = 8
rowHeight = 22 + spriteH + margin
headerHeight = 44
columns = 3

comparisonSheet ∷ Inputs → ViewFacing → Image PixelRGBA8
comparisonSheet inputs facing = runST $ do
  let title = "CPU GENERATED IMAGE EVIDENCE - NOT AN ENGINE SCREENSHOT - FACING " <> map toUpper (facingName facing) <> " - " <> recipeVersion
      width = max (margin + columns * (spriteW + margin)) (2 * margin + textWidth 2 title)
      height = headerHeight + 15 * rowHeight
  canvas ← createMutableImage width height background
  text canvas margin 6 2 title
  forM_ (zip [0 ..] ["NORMALS", "CUTOUT ON LOAM", "KNOWN LOAM + FOG BLANK"]) $ \(n, heading) →
    text canvas (margin + n * (spriteW + margin)) 26 2 heading
  forM_ (zip [0 ..] (filter ((== facing) . lookupFacing) allLookups)) $ \(row, entry) → do
    let top = headerHeight + row * rowHeight
        view = lookupView entry
        corrected = mapSource (lookupOrdinary entry)
        loam = colourSource inputs "loam"
        blank = colourSource inputs "blanktexture"
        column n = margin + n * (spriteW + margin)
    text canvas margin top 2 ("MASK " <> show (cornerMaskValue (lookupWorld entry)) <> " " <> maskName (lookupWorld entry) <> " -> VIEW " <> show (cornerMaskValue view) <> " " <> maskName view)
    forM_ [0 .. columns - 1] $ \n → fillRect canvas (column n) (top + 12) spriteW spriteH panel
    sprite canvas (column 0) (top + 12) cell $ \x y →
      if sourceAlpha corrected x y == 0 then Nothing else Just (sourceRgb corrected x y)
    sprite canvas (column 1) (top + 12) cell $ \x y →
      if sourceAlpha corrected x y /= 0 && sourceAlpha loam x y /= 0 then Just (sourceRgb loam x y) else Nothing
    let (knownKey, fogKey) = knownAndFogKeys entry
        knownMap = mapSource knownKey
        fogCovers x y = maybe False (\key → sourceAlpha (mapSource key) x y /= 0) fogKey
    sprite canvas (column 2) (top + 12) cell $ \x y →
      if fogCovers x y && sourceAlpha blank x y /= 0
        then Just (sourceRgb blank x y)
        else
          if sourceAlpha knownMap x y /= 0 && sourceAlpha loam x y /= 0
            then Just (sourceRgb loam x y)
            else Nothing
  freezeImage canvas

-- ---------------------------------------------------------------------------
-- The joined sheet

data JoinedView = NormalsView | ArtView
  deriving stock (Eq, Show)

-- | The two title lines of a joined sheet, drawn at scale 2 in a 28-pixel band.
joinedTitleLines ∷ ViewFacing → JoinedView → [String]
joinedTitleLines facing view =
  [ "CPU GENERATED IMAGE EVIDENCE"
  , "JOINED " <> (case view of NormalsView → "NORMALS"; ArtView → "LOAM CUTOUT") <> " - FACING " <> map toUpper (facingName facing)
  ]

joinedSheet ∷ Inputs → ViewFacing → JoinedView → Image PixelRGBA8
joinedSheet inputs facing view = runST $ do
  let placed =
        sortOn
          (\(dx, dy, _) → (dx + dy, dx, dy))
          [ (dx, dy, entry)
          | (index, entry) ← zip [0 ∷ Int ..] (filter ((== facing) . lookupFacing) allLookups)
          , let (wx, wy) = (index `mod` 4, index `div` 4)
          , let (dx, dy) = turnedOffset facing (toInteger wx, toInteger wy)
          ]
      xs = [fromInteger (48 * (dx - dy)) | (dx, dy, _) ← placed]
      ys = [fromInteger (24 * (dx + dy)) | (dx, dy, _) ← placed]
      left = minimum xs
      top = minimum ys
      width = max (maximum xs - left + canvasWidth + 2 * margin) (2 * margin + maximum (map (textWidth 2) (joinedTitleLines facing view)))
      height = maximum ys - top + canvasHeight + 2 * margin + 28
      loam = colourSource inputs "loam"
  canvas ← createMutableImage width height background
  forM_ (zip [0 ..] (joinedTitleLines facing view)) $ \(line, title) → text canvas margin (3 + line * 12) 2 title
  forM_ placed $ \(dx, dy, entry) → do
    let source = mapSource (lookupOrdinary entry)
        ox = margin + fromInteger (48 * (dx - dy)) - left
        oy = 28 + margin + fromInteger (24 * (dx + dy)) - top
    sprite canvas ox oy 1 $ \x y →
      if sourceAlpha source x y == 0
        then Nothing
        else case view of
          NormalsView → Just (sourceRgb source x y)
          ArtView → if sourceAlpha loam x y /= 0 then Just (sourceRgb loam x y) else Nothing
  freezeImage canvas

-- | A world offset between cells as the view frame sees it (one positive
-- quarter turn takes @(dx, dy)@ to @(-dy, dx)@), as the planner's projection does.
turnedOffset ∷ ViewFacing → (Integer, Integer) → (Integer, Integer)
turnedOffset facing offset = iterate quarter offset !! turnCount (facingTurns facing)
  where
    quarter (dx, dy) = (negate dy, dx)

-- ---------------------------------------------------------------------------
-- The index

evidenceIndex ∷ [(FilePath, ByteString)] → Json
evidenceIndex images =
  JObject
    [ ("schema", JString "hetoimasia.facemap-evidence/2")
    , ("label", JString "CPU generated-image evidence, not engine screenshots, shader output or GPU qualification")
    , ("recipe", JString recipeVersion)
    , ("images", JArray [JObject [("path", JString name), ("sha256", JString (sha256Hex bytes))] | (name, bytes) ← images])
    , ("lookups", JArray (map lookupRecord allLookups))
    ]
  where
    lookupRecord entry =
      let corrected = mapSource (lookupOrdinary entry)
       in JObject
            [ ("facing", JString (facingName (lookupFacing entry)))
            , ("world", JNumber (toInteger (cornerMaskValue (lookupWorld entry))))
            , ("view", JNumber (toInteger (cornerMaskValue (lookupView entry))))
            , ("opaqueTexels", JNumber (toInteger (length [() | y ← [0 .. canvasHeight - 1], x ← [0 .. canvasWidth - 1], sourceAlpha corrected x y /= 0])))
            ]
