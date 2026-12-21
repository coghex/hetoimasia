-- | The service end to end over the ordinary arrival host: open, attach, the
-- three reads, removal, and the authority rules.
module Test.TerrainRuntime.Basic (spec) where

import Hetoimasia.Terrain.Cell (Cell (..), zRangeHi, zRangeLo)
import Hetoimasia.Terrain.Coordinate (RegionCoord (..), axisFromInteger)
import Hetoimasia.Terrain.Generated (GeneratedShape (..), GeneratorSpec (..), Stretch (..))
import Hetoimasia.Terrain.Query (QueryError (..), Run (..), occupiedLevel)
import Hetoimasia.Terrain.Residency (ArenaId (..), Revision (..))
import Hetoimasia.Terrain.Runtime
import Test.Hspec
import Test.TerrainRuntime.Fixtures

spec ∷ Spec
spec = describe "The terrain service" $ do
  it "opens an arena, reads a cell, removes it and reads air at the next revision" $
    withService defaultConfig $ \svc → do
      client <- okOf (registerClient svc)
      lease <- okOf (openGeneratedArena svc client "main" groundSpec) >>= await svc >>= expectSuccess
      atFirst <- okOf (cellAt svc lease (tile 3 4 5)) >>= await svc >>= expectSuccess
      cellRevision atFirst `shouldBe` Revision 0
      case cellValue atFirst of
        CornerSolid {} → pure ()
        other → expectationFailure ("expected a solid cell, got " <> show other)
      removed <- okOf (removeAt svc lease (tile 3 4 5) Nothing) >>= await svc >>= expectSuccess
      removed `shouldBe` RemoveAnswer (cellIncarnation atFirst) (Revision 1) True
      atSecond <- okOf (cellAt svc lease (tile 3 4 5)) >>= await svc >>= expectSuccess
      cellRevision atSecond `shouldBe` Revision 1
      cellValue atSecond `shouldBe` Air
      -- A neighbour is untouched.
      neighbour <- okOf (cellAt svc lease (tile 3 4 6)) >>= await svc >>= expectSuccess
      neighbour `shouldBe` atFirst {cellValue = cellValue neighbour, cellRevision = Revision 1}
      inspectInvariants svc >>= (`shouldBe` [])
      inspectDefects svc >>= (`shouldBe` [])
      _ <- pure (ArenaId 0)
      pure ()

  it "answers a complete column and a surface, through edits" $
    withService defaultConfig $ \svc → do
      (_, lease) <- openGround svc "columns"
      runs <- okOf (columnAt svc lease (column 0 0) (range (-5) 3)) >>= await svc >>= expectSuccess
      [(zRangeLo (runRange r), zRangeHi (runRange r), cellMaterial (runCell r)) | r <- columnAnswerRuns runs]
        `shouldBe` [(-5, -3, Just ("stone", 15)), (-3, 3, Just ("soil", 15))]
      top <- okOf (surfaceAt svc lease (column 0 0)) >>= await svc >>= expectSuccess
      fmap occupiedLevel (surfaceTop top) `shouldBe` Just (axis 39)
      -- Remove the top and a cell in the middle: the answers follow the edits.
      _ <- removeCell' svc lease (tile 0 0 39)
      _ <- removeCell' svc lease (tile 0 0 0)
      edited <- okOf (surfaceAt svc lease (column 0 0)) >>= await svc >>= expectSuccess
      (fmap occupiedLevel (surfaceTop edited), surfaceRevision edited) `shouldBe` (Just (axis 38), Revision 2)
      gapped <- okOf (columnAt svc lease (column 0 0) (range (-2) 3)) >>= await svc >>= expectSuccess
      [(zRangeLo (runRange r), zRangeHi (runRange r), cellMaterial (runCell r)) | r <- columnAnswerRuns gapped]
        `shouldBe` [(-2, 0, Just ("soil", 15)), (0, 1, Nothing), (1, 3, Just ("soil", 15))]
      columnRevision gapped `shouldBe` Revision 2
      settleChecks svc

  it "settles too_large for a column answer past the run limit and never truncates" $
    withService defaultConfig $ \svc → do
      client <- okOf (registerClient svc)
      lease <- okOf (openGeneratedArena svc client "busy" alternating) >>= await svc >>= expectSuccess
      okOf (columnAt svc lease (column 0 0) (range 0 1200)) >>= await svc
        >>= (`shouldBe` Left (Failed (TooLarge (TooManyRuns 1024))))
      -- A range past the level limit is refused before admission.
      columnAt svc lease (column 0 0) (range 0 9000) >>= \r → fmap (const ()) (refusedWith r) `shouldBe` Just ()
      -- The narrower range is a complete answer.
      narrow <- okOf (columnAt svc lease (column 0 0) (range 0 1000)) >>= await svc >>= expectSuccess
      length (columnAnswerRuns narrow) `shouldBe` 1000
      settleChecks svc
  where
    axis z = either (error . show) id (axisFromInteger z)

-- | Stone from level 0 to the sky level, 2,000, with air at every even level below 1,200 in column (0, 0) alone.
alternating ∷ GeneratorSpec Ground
alternating =
  groundSpec
    { genLowest = 0
    , genHighest = 2000
    , genSkyLevel = const 2000
    , genChunk = \(RegionCoord rx ry rz) lx ly →
        let holed z = (rx, ry, lx, ly) == (0, 0, 0, 0) && z < 1200 && even z
         in [if z >= 2000 || holed z then AirStretch 1 else SolidStretch 1 Stone FullBlock | z ← [rz * 32 .. rz * 32 + 31]]
    }
