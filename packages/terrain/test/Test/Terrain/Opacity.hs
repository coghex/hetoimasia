-- | Examples proving what the terrain package's boundary exposes to a client.
--
-- A suite inside the package shares its module environment and can reach every
-- constructor, so it cannot observe the boundary. These examples compile
-- separate single-module clients with the harness from
-- "Test.Support.ExternalClient", exposing @base@ and @hetoimasia-terrain@ and
-- hiding everything else.
--
-- Three clients must be accepted, linked and run: one uses the public coordinate,
-- shape and geometry interfaces end to end, one uses the opening interface (the
-- exact portals of a cell and the connections between neighbors, TRA-13), and the
-- other validates limits and drives the residency model, which is both the
-- environment control and the evidence that the supported operations stay usable.
-- Every
-- other client must be refused, each for the specific diagnostic that names its
-- cause, so a missing package or an absent compiler can never pass for the
-- boundary holding:
--
-- * the constructor of a checked value (an axis coordinate, a local offset, a
--   corner mask, a shape key, a rotation count, a convex
--   piece, a ray, a solid, an opening region, a cell's
--   openings, a component, a portal, a placed portal, a component reference, a
--   portal connection, validated limits, the residency model or a coverage)
--   cannot be named, so a
--   client cannot build an out-of-range coordinate, an unsupported mask, an
--   unnormalized turn, a ray with no direction or a forged opening: @GHC-10237@
--   for an import, and @GHC-01928@ (an illegal term-level use of the type
--   constructor) for a use of the constructor in an expression, and @GHC-88464@
--   for a shape key's own constructor, which shares no name with the type;
-- * the retired side family is gone from the interface: every name it had (the
--   side shape identity and its operations, the side solid and its point and
--   ray queries, the numeric layer constructor and its accessor) is refused
--   as not exported, and a numeric layer constructor use as not in scope;
-- * an exported accessor of a checked value (a convex piece or a ray) is a function,
--   never a field label, and the fields of validated limits and of the model are
--   not exported at all, so record-update syntax cannot rewrite one;
-- * each private module is refused as a hidden module of the package's main
--   library, @GHC-87110@.
module Test.Terrain.Opacity (spec) where

import Control.Monad (forM_)
import System.Exit (ExitCode (ExitFailure, ExitSuccess))
import System.FilePath ((</>))
import System.Process (CreateProcess (cwd), proc)
import Test.Hspec (Spec, describe, expectationFailure, it, shouldBe, shouldContain, shouldNotContain)
import Test.Support.ExternalClient (Client (..), Mode (..), clientRunBound, rejectedBecause, withPackageClient)
import Test.Support.Subprocess (runCaptured)

spec ∷ Spec
spec = describe "Terrain opacity across the package boundary" $ do
  forM_ accepted $ \(label, source, expected) →
   it label $
    withClient "Main.hs" source $ \compile → do
      outcome ← compile Link
      case clientStatus outcome of
        ExitSuccess → pure ()
        status →
          expectationFailure
            ( "the supported client must compile, but the compiler exited with "
                <> show status
                <> ":\n"
                <> clientOutput outcome
            )
      (status, out, err) ←
        runCaptured
          clientRunBound
          (proc (clientDirectory outcome </> "client") []) {cwd = Just (clientDirectory outcome)}
          ""
      status `shouldBe` ExitSuccess
      err `shouldBe` ""
      lines out `shouldBe` expected

  forM_ constructors $ \(name, imports, source) →
    it ("rejects a client that names the constructor of " <> name) $
      withClient "Client.hs" (clientImporting imports source) $ \compile → do
        outcome ← compile Typecheck
        rejectedBecause outcome "GHC-10237"
        clientOutput outcome `shouldContain` name

  forM_ forged $ \(name, imports, source) →
    it ("rejects a client that builds " <> name <> " from its constructor") $
      withClient "Client.hs" (clientImporting imports source) $ \compile → do
        outcome ← compile Typecheck
        -- The type is imported without its constructor, so using the
        -- constructor in an expression is an illegal term-level use of the type.
        rejectedBecause outcome "GHC-01928"
        clientOutput outcome `shouldContain` "Illegal term-level use of the type constructor"
        clientOutput outcome `shouldContain` name

  -- A shape key has a constructor with a name of its own, so a client that
  -- imports only the type and applies it finds no such data constructor.
  it "rejects a client that forges a shape key with the constructor CornerKey" $
    withClient "Client.hs" (clientImporting ["import Hetoimasia.Terrain.Shape (CornerMask, ShapeKey)"] ["cornerOf :: CornerMask → ShapeKey", "cornerOf = CornerKey"]) $ \compile → do
      outcome ← compile Typecheck
      rejectedBecause outcome "GHC-88464"
      clientOutput outcome `shouldContain` "Data constructor not in scope"
      clientOutput outcome `shouldContain` "CornerKey"

  forM_ removedNames $ \(name, imports) →
    it ("rejects a client that imports the removed name " <> name) $
      withClient "Client.hs" (clientImporting imports []) $ \compile → do
        outcome ← compile Typecheck
        rejectedBecause outcome "GHC-61689"
        clientOutput outcome `shouldContain` name

  -- The numeric layer constructor is gone: a layer with a shape number stops
  -- compiling, whatever the number, and only the corner layer remains. The
  -- type keeps its name, which is a type and not a term.
  forM_
    [ ("LayerSpec", "oldLayer = LayerSpec (Just 0) (Just 1) \"a\" 0", "GHC-01928", "Illegal term-level use of the type constructor")
    , ("SpecSolid", "oldCell = SpecSolid \"a\" 0", "GHC-88464", "Data constructor not in scope")
    ]
    $ \(name, definition, code, message) →
      it ("rejects a client that uses the removed constructor " <> name) $
        withClient "Client.hs" (clientImporting ["import Hetoimasia.Terrain.Source (CellSpec (..), LayerSpec (..))"] [definition]) $ \compile → do
          outcome ← compile Typecheck
          rejectedBecause outcome code
          clientOutput outcome `shouldContain` message
          clientOutput outcome `shouldContain` name

  forM_ recordUpdates $ \(name, imports, source) →
    it ("rejects a client that rewrites " <> name <> " with record-update syntax") $
      withClient "Client.hs" (clientImporting imports source) $ \compile → do
        outcome ← compile Typecheck
        -- Every accessor is a plain function, not a field label, so the update
        -- is refused for naming something that is not a record field.
        rejectedBecause outcome "GHC-22385"
        clientOutput outcome `shouldContain` "Not in scope: record field"
        clientOutput outcome `shouldContain` name

  forM_ hidden $ \module' →
    it ("rejects a client that imports the hidden module " <> module') $
      withClient "Client.hs" (unlines ["module Client () where", "", "import " <> module']) $ \compile → do
        outcome ← compile Typecheck
        case clientStatus outcome of
          ExitFailure _ → pure ()
          ExitSuccess →
            expectationFailure ("the client compiled, so " <> module' <> " is reachable:\n" <> clientOutput outcome)
        clientOutput outcome `shouldContain` module'
        -- Found in the main library and refused as hidden; naming that unit
        -- tells this apart from a missing module or an unresolvable package.
        clientOutput outcome `shouldContain` "GHC-87110"
        clientOutput outcome `shouldContain` "hetoimasia-terrain-0.1.0.0"
        clientOutput outcome `shouldNotContain` "cannot satisfy"
        clientOutput outcome `shouldNotContain` "Could not find module"

withClient ∷ FilePath → String → ((Mode → IO Client) → IO ()) → IO ()
withClient = withPackageClient ["base", "hetoimasia-terrain"]

-- | The clients that must be accepted, linked and run, with their output.
accepted ∷ [(String, String, [String])]
accepted =
  [ ("accepts and runs a client using the public coordinate, shape and geometry interfaces", supportedClient, supportedOutput)
  , ("accepts and runs a client using the public opening interface: portals, components and connections", openingClient, openingOutput)
  , ("accepts and runs a client that validates limits and drives the residency model through its public interface", residencyClient, residencyOutput)
  , ("accepts and runs a client that validates limits and compiles source connectivity through its public interface", connectivityClient, connectivityOutput)
  , ("accepts and runs a client that stages a removal, runs discovery and reads knowledge through the public interface", discoveryClient, discoveryOutput)
  , ("accepts and runs a client that prepares a closure and reads its candidate from the private records and the header", closureClient, closureOutputs)
  ]

-- | The modules hidden inside the main library.
hidden ∷ [String]
hidden =
  [ "Hetoimasia.Terrain.Internal.Cell"
  , "Hetoimasia.Terrain.Internal.Changes"
  , "Hetoimasia.Terrain.Internal.Column"
  , "Hetoimasia.Terrain.Internal.Connectivity.Index"
  , "Hetoimasia.Terrain.Internal.Connectivity.Kind"
  , "Hetoimasia.Terrain.Internal.Connectivity.Limits"
  , "Hetoimasia.Terrain.Internal.Connectivity.Prepare"
  , "Hetoimasia.Terrain.Internal.Coordinate"
  , "Hetoimasia.Terrain.Internal.Corner"
  , "Hetoimasia.Terrain.Internal.Discovery.Core"
  , "Hetoimasia.Terrain.Internal.Discovery.Limits"
  , "Hetoimasia.Terrain.Internal.Discovery.Records"
  , "Hetoimasia.Terrain.Internal.Generated"
  , "Hetoimasia.Terrain.Internal.Interval"
  , "Hetoimasia.Terrain.Internal.Packed"
  , "Hetoimasia.Terrain.Internal.Polygon"
  , "Hetoimasia.Terrain.Internal.Polytope"
  , "Hetoimasia.Terrain.Internal.Residency.Coverage"
  , "Hetoimasia.Terrain.Internal.Residency.Limits"
  , "Hetoimasia.Terrain.Internal.Residency.Model"
  , "Hetoimasia.Terrain.Internal.Shape"
  , "Hetoimasia.Terrain.Internal.Source"
  ]

clientImporting ∷ [String] → [String] → String
clientImporting imports body = unlines (["module Client () where", ""] <> imports <> [""] <> body)

-- | Every name of the retired side family, imported from the module that
-- exported it: the module no longer exports it.
removedNames ∷ [(String, [String])]
removedNames =
  [ (name, ["import " <> module' <> " (" <> name <> ")"])
  | (module', names) ←
      [ ("Hetoimasia.Terrain.Shape", ["ShapeId", "mkShapeId", "shapeIdValue", "allShapeIds", "shapeName", "shapeSides", "shapeFromSides", "sideBit", "sideKey", "keySide", "rotateShape", "viewShape", "worldShape"])
      , ("Hetoimasia.Terrain.Geometry", ["Solid", "shapeSolid", "classifyPoint", "castRay", "castSegment", "solidPlanes", "solidFaces", "solidVertices", "solidShape"])
      , ("Hetoimasia.Terrain.Opening", ["shapeOpenings", "openingsShape"])
      , ("Hetoimasia.Terrain.Source", ["layerShape"])
      ]
  , name ← names
  ]

-- | A constructor imported by name: the constructor is private, so the import
-- is refused (the type is exported abstractly).
constructors ∷ [(String, [String], [String])]
constructors =
  [ ("AxisCoord", ["import Hetoimasia.Terrain.Coordinate (AxisCoord (AxisCoord))"], [])
  , ("LocalCoord", ["import Hetoimasia.Terrain.Coordinate (LocalCoord (LocalCoord))"], [])
  , ("CornerMask", ["import Hetoimasia.Terrain.Shape (CornerMask (CornerMask))"], [])
  , ("ShapeKey", ["import Hetoimasia.Terrain.Shape (ShapeKey (CornerKey))"], [])
  , ("Turns", ["import Hetoimasia.Terrain.Shape (Turns (Turns))"], [])
  , ("ConvexPiece", ["import Hetoimasia.Terrain.Geometry (ConvexPiece (ConvexPiece))"], [])
  , ("Ray", ["import Hetoimasia.Terrain.Geometry (Ray (Ray))"], [])
  , ("Opening", ["import Hetoimasia.Terrain.Opening (Opening (Opening))"], [])
  , ("CellOpenings", ["import Hetoimasia.Terrain.Opening (CellOpenings (CellOpenings))"], [])
  , ("Component", ["import Hetoimasia.Terrain.Opening (Component (Component))"], [])
  , ("Portal", ["import Hetoimasia.Terrain.Opening (Portal (Portal))"], [])
  , ("PlacedPortal", ["import Hetoimasia.Terrain.Opening (PlacedPortal (PlacedPortal))"], [])
  , ("ComponentRef", ["import Hetoimasia.Terrain.Opening (ComponentRef (ComponentRef))"], [])
  , ("PortalConnection", ["import Hetoimasia.Terrain.Opening (PortalConnection (PortalConnection))"], [])
  , ("MaterialId", ["import Hetoimasia.Terrain.Cell (MaterialId (MaterialId))"], [])
  , ("ZRange", ["import Hetoimasia.Terrain.Cell (ZRange (ZRange))"], [])
  , ("PackedCell", ["import Hetoimasia.Terrain.Palette (PackedCell (PackedCell))"], [])
  , ("Palette", ["import Hetoimasia.Terrain.Palette (Palette (Palette))"], [])
  , ("Source", ["import Hetoimasia.Terrain.Source (Source (Source))"], [])
  , ("Changes", ["import Hetoimasia.Terrain.Changes (Changes (Changes))"], [])
  , ("Segment", ["import Hetoimasia.Terrain.Segment (Segment (Segment))"], [])
  , ("Resident", ["import Hetoimasia.Terrain.Resident (Resident (Resident))"], [])
  , ("Limits", ["import Hetoimasia.Terrain.Residency (Limits (Limits))"], [])
  , ("Model", ["import Hetoimasia.Terrain.Residency (Model (Model))"], [])
  , ("Coverage", ["import Hetoimasia.Terrain.Residency (Coverage (Coverage))"], [])
  , ("ConnectivityLimits", ["import Hetoimasia.Terrain.Connectivity (ConnectivityLimits (ConnectivityLimits))"], [])
  , ("Connectivity", ["import Hetoimasia.Terrain.Connectivity (Connectivity (Connectivity))"], [])
  , ("ComponentKey", ["import Hetoimasia.Terrain.Connectivity (ComponentKey (ComponentKey))"], [])
  , ("Preparation", ["import Hetoimasia.Terrain.Connectivity (Preparation (Preparation))"], [])
  , ("DiscoveryLimits", ["import Hetoimasia.Terrain.Discovery (DiscoveryLimits (DiscoveryLimits))"], [])
  , ("Env", ["import Hetoimasia.Terrain.Discovery (Env (Env))"], [])
  , ("Candidate", ["import Hetoimasia.Terrain.Discovery (Candidate (Candidate))"], [])
  , ("Retained", ["import Hetoimasia.Terrain.Discovery (Retained (Retained))"], [])
  , ("ClosureTaken", ["import Hetoimasia.Terrain.Discovery (ClosureTaken (ClosureTaken))"], [])
  , ("WorkRecord", ["import Hetoimasia.Terrain.Discovery (WorkRecord (WorkState))"], [])
  ]

-- | A value forged by applying a private constructor the client never imported.
forged ∷ [(String, [String], [String])]
forged =
  [ ("AxisCoord", ["import Hetoimasia.Terrain.Coordinate (AxisCoord, TileCoord (..))"], ["outOfRange :: TileCoord", "outOfRange = TileCoord (AxisCoord 4611686018427387904) (AxisCoord 0) (AxisCoord 0)"])
  , ("CornerMask", ["import Hetoimasia.Terrain.Shape (CornerMask)"], ["unsupported :: CornerMask", "unsupported = CornerMask 99"])
  , ("Turns", ["import Hetoimasia.Terrain.Shape (Turns)"], ["unnormalized :: Turns", "unnormalized = Turns 7"])
  , ("ConvexPiece", ["import Hetoimasia.Terrain.Geometry (ConvexPiece)"], ["thin :: ConvexPiece", "thin = ConvexPiece [] []"])
  , ("Ray", ["import Hetoimasia.Terrain.Geometry (Ray, V3 (..))"], ["noDirection :: Ray", "noDirection = Ray (V3 0 0 0) (V3 0 0 0)"])
  , ("MaterialId", ["import Hetoimasia.Terrain.Cell (MaterialId)"], ["unchecked :: MaterialId", "unchecked = MaterialId \"\""])
  , ("ZRange", ["import Hetoimasia.Terrain.Cell (ZRange)"], ["inverted :: ZRange", "inverted = ZRange 5 5"])
  , ("PackedCell", ["import Hetoimasia.Terrain.Palette (PackedCell)"], ["airWithShape :: PackedCell", "airWithShape = PackedCell 5"])
  , -- A region that claims an opening a shape does not have, an air cell that
    -- claims no component, and a connection that claims an overlap.
    ("Opening", ["import Hetoimasia.Terrain.Opening (Opening)"], ["wholeFace :: Opening", "wholeFace = Opening [[(0, 0), (1, 0), (1, 1), (0, 1)]] []"])
  , ("CellOpenings", ["import Hetoimasia.Terrain.Opening (CellOpenings)"], ["sealed :: CellOpenings", "sealed = CellOpenings Nothing []"])
  , ("Component", ["import Hetoimasia.Terrain.Opening (Component)"], ["second :: Component", "second = Component 1 []"])
  , ("Portal", ["import Hetoimasia.Terrain.Opening (Portal)"], ["unowned :: Portal", "unowned = Portal undefined 9 undefined"])
  , ("PlacedPortal", ["import Hetoimasia.Terrain.Opening (PlacedPortal)"], ["elsewhere :: PlacedPortal", "elsewhere = PlacedPortal undefined undefined"])
  , ("ComponentRef", ["import Hetoimasia.Terrain.Opening (ComponentRef)"], ["nowhere :: ComponentRef", "nowhere = ComponentRef undefined 3"])
  , ("PortalConnection", ["import Hetoimasia.Terrain.Opening (PortalConnection)"], ["overlap :: PortalConnection", "overlap = PortalConnection undefined undefined undefined 1 []"])
  , ("Source", ["import Hetoimasia.Terrain.Source (Source)"], ["unvalidated :: Source", "unvalidated = Source [] mempty mempty 0 0 0"])
  , ("Limits", ["import Hetoimasia.Terrain.Residency (Limits)"], ["zeroed :: Limits", "zeroed = Limits 0 0 0 0 0 0 0 0"])
  , ("Model", ["import Hetoimasia.Terrain.Residency (Model)"], ["empty :: Model", "empty = Model"])
  , ("Coverage", ["import Hetoimasia.Terrain.Residency (Coverage)"], ["everything :: Coverage", "everything = Coverage undefined"])
  , -- A validated limit that claims no bound at all, a result that claims a
    -- component it never compiled, a component key for a cell that has no such
    -- void, and a suspended preparation that claims to be finished.
    ("ConnectivityLimits", ["import Hetoimasia.Terrain.Connectivity (ConnectivityLimits)"], ["zeroed :: ConnectivityLimits", "zeroed = ConnectivityLimits 0 0 0 0 0 0"])
  , ("Connectivity", ["import Hetoimasia.Terrain.Connectivity (Connectivity)"], ["claimed :: Connectivity", "claimed = Connectivity undefined undefined undefined undefined undefined undefined undefined undefined undefined"])
  , ("ComponentKey", ["import Hetoimasia.Terrain.Connectivity (ComponentKey)"], ["forgedKey :: ComponentKey", "forgedKey = ComponentKey undefined Nothing Nothing Nothing"])
  , ("Preparation", ["import Hetoimasia.Terrain.Connectivity (Preparation)"], ["finished :: Preparation", "finished = Preparation undefined undefined undefined"])
  , -- Validated discovery limits that claim no bound, a candidate that claims
    -- a delta nobody staged, retained state that claims a knowledge nobody
    -- earned and an environment built without its checked limits.
    ("DiscoveryLimits", ["import Hetoimasia.Terrain.Discovery (DiscoveryLimits)"], ["zeroed :: DiscoveryLimits", "zeroed = DiscoveryLimits 0 0 0 0 0 0 0 0"])
  , ("Env", ["import Hetoimasia.Terrain.Discovery (Env)"], ["bare :: Env", "bare = Env undefined undefined undefined"])
  , ("Candidate", ["import Hetoimasia.Terrain.Discovery (Candidate)"], ["claimed :: Candidate", "claimed = Candidate undefined undefined [] True True undefined"])
  , ("Retained", ["import Hetoimasia.Terrain.Discovery (Retained)"], ["claimed :: Retained", "claimed = Retained undefined undefined"])
  ]

-- | A checked value rewritten through an exported accessor used as a field
-- label. Each accessor is a function, so none can be updated.
recordUpdates ∷ [(String, [String], [String])]
recordUpdates =
  [ ("piecePlanes", ["import Hetoimasia.Terrain.Geometry (ConvexPiece, piecePlanes)"], ["emptied :: ConvexPiece → ConvexPiece", "emptied p = p {piecePlanes = []}"])
  , -- Opening values are read through functions only: no field label rewrites an
    -- opening, a component, a portal or the area of a connection.
    ("portalOpening", ["import Hetoimasia.Terrain.Opening (Portal, portalOpening)"], ["widened :: Portal → Portal", "widened p = p {portalOpening = undefined}"])
  , ("componentPortals", ["import Hetoimasia.Terrain.Opening (Component, componentPortals)"], ["emptied :: Component → Component", "emptied c = c {componentPortals = []}"])
  , ("cellComponents", ["import Hetoimasia.Terrain.Opening (CellOpenings, cellComponents)"], ["emptied :: CellOpenings → CellOpenings", "emptied o = o {cellComponents = []}"])
  , ("connectionArea", ["import Hetoimasia.Terrain.Opening (PortalConnection, connectionArea)"], ["inflated :: PortalConnection → PortalConnection", "inflated c = c {connectionArea = 1}"])
  , ("placedTile", ["import Hetoimasia.Terrain.Opening (PlacedPortal, placedTile)"], ["moved :: PlacedPortal → PlacedPortal", "moved p = p {placedTile = undefined}"])
  , ("rayDirection", ["import Hetoimasia.Terrain.Geometry (Ray, V3 (..), rayDirection)"], ["noDirection :: Ray → Ray", "noDirection r = r {rayDirection = V3 0 0 0}"])
  , ("rayOrigin", ["import Hetoimasia.Terrain.Geometry (Ray, V3 (..), rayOrigin)"], ["moved :: Ray → Ray", "moved r = r {rayOrigin = V3 0 0 0}"])
  , -- A validated limit cannot be rewritten after validation: the fields of Limits
    -- are not exported at all, so the update names no field.
    ("lResident", ["import Hetoimasia.Terrain.Residency (Limits, defaultLimits)"], ["zeroed :: Limits", "zeroed = defaultLimits {lResident = 0}"])
  , ("lJobs", ["import Hetoimasia.Terrain.Residency (Limits, defaultLimits)"], ["unlimited :: Limits", "unlimited = defaultLimits {lJobs = 1000000}"])
  , ("mClock", ["import Hetoimasia.Terrain.Residency (Model, defaultLimits, newModel)"], ["rewound :: Model", "rewound = (newModel defaultLimits) {mClock = 0}"])
  , ("mTargets", ["import Hetoimasia.Terrain.Residency (Model, defaultLimits, newModel)"], ["forged :: Model", "forged = (newModel defaultLimits) {mTargets = undefined}"])
  , -- A validated connectivity limit cannot be rewritten either: its accessors
    -- are functions and its fields are not exported.
    ("limitWorkSteps", ["import Hetoimasia.Terrain.Connectivity (ConnectivityLimits, defaultConnectivityLimits, limitWorkSteps)"], ["unbounded :: ConnectivityLimits", "unbounded = defaultConnectivityLimits {limitWorkSteps = 1000000000}"])
  , ("lQuantum", ["import Hetoimasia.Terrain.Connectivity (ConnectivityLimits, defaultConnectivityLimits)"], ["greedy :: ConnectivityLimits", "greedy = defaultConnectivityLimits {lQuantum = 1000000}"])
  , ("lNodes", ["import Hetoimasia.Terrain.Connectivity (ConnectivityLimits, defaultConnectivityLimits)"], ["greedy :: ConnectivityLimits", "greedy = defaultConnectivityLimits {lNodes = 1000000}"])
  , -- Discovery limits, candidates and retained state are rewritten through no
    -- field either: the accessors are functions and the fields are not exported.
    ("limitBatchUpdates", ["import Hetoimasia.Terrain.Discovery (DiscoveryLimits, defaultDiscoveryLimits, limitBatchUpdates)"], ["unbounded :: DiscoveryLimits", "unbounded = defaultDiscoveryLimits {limitBatchUpdates = 1000}"])
  , ("lBatch", ["import Hetoimasia.Terrain.Discovery (DiscoveryLimits, defaultDiscoveryLimits)"], ["unbounded :: DiscoveryLimits", "unbounded = defaultDiscoveryLimits {lBatch = 1000}"])
  , ("candidateWrites", ["import Hetoimasia.Terrain.Discovery (Candidate, candidateWrites)"], ["emptied :: Candidate → Candidate", "emptied c = c {candidateWrites = []}"])
  , ("candidateBase", ["import Hetoimasia.Terrain.Discovery (Candidate, candidateBase)"], ["rebased :: Candidate → Candidate", "rebased c = c {candidateBase = undefined}"])
  , ("retainedHeader", ["import Hetoimasia.Terrain.Discovery (Retained, retainedHeader)"], ["rewound :: Retained → Retained", "rewound r = r {retainedHeader = undefined}"])
  ]

supportedClient ∷ String
supportedClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Cell"
    , "import Hetoimasia.Terrain.Changes"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Geometry"
    , "import Hetoimasia.Terrain.Palette"
    , "import Hetoimasia.Terrain.Query"
    , "import Hetoimasia.Terrain.Resident"
    , "import Hetoimasia.Terrain.Segment"
    , "import Hetoimasia.Terrain.Shape"
    , "import Hetoimasia.Terrain.Source"
    , ""
    , "main :: IO ()"
    , "main = do"
    , "  print (fmap axisValue (axisFromInteger 4611686018427387903))"
    , "  print (axisFromInteger 4611686018427387904)"
    , "  print (mkCornerMask 16)"
    , "  case mkCornerMask 5 of"
    , "    Left e -> print e"
    , "    Right m -> do"
    , "      print (fmap (length . convexPieces) (resolveCorner m))"
    , "      print (surfaceHeight (resolveCorner m) (1/2) (1/2))"
    , "      print (surfaceHeight (resolveCorner m) 2 0)"
    , "  print (length allShapeKeys)"
    , "  case tileCoord (-1) 0 (-33) of"
    , "    Left e -> print e"
    , "    Right t -> let (RegionCoord rx _ rz, l) = decomposeTile t in print (rx, rz, localX l, localZ l)"
    , "  case mkCornerMask 12 >>= maybe (Left (UnsupportedCornerMask 12)) Right . resolveCorner of"
    , "    Left e -> print e"
    , "    Right key -> do"
    , "      print (length (boundaryFaces key))"
    , "      print (classifyKeyPoint key (V3 (1/4) (3/4) (1/4)))"
    , "      print (cornerMaskValue (keyCorner (rotateKey (turns 1) key)))"
    , "      print (fmap (fmap hitParameter . castKeyRay key) (mkRay (V3 (1/4) (3/4) 2) (V3 0 0 (-1))))"
    , "  let definition = SourceSpec [\"soil\", \"stone\"] [CornerLayerSpec Nothing (Just (-3)) \"stone\" 15, CornerLayerSpec (Just (-3)) (Just 1) \"soil\" 5] []"
    , "  print (either show (const \"accepted\") (mkSource defaultSourceLimits definition {specMaterials = [\"a\", \"a\"]}))"
    , "  print (mkZRange 5 5)"
    , "  print (mkMaterialId \"\")"
    , "  case (mkSource defaultSourceLimits definition, tileCoord 0 0 (-1), mkColumn 0 0, mkZRange (-5) 3) of"
    , "    (Right source, Right t, Right column, Right range) -> do"
    , "      case cellAt source emptyChanges t of"
    , "        CornerSolid m k -> print (materialIdString m, cornerMaskValue k)"
    , "        Air -> putStrLn \"air\""
    , "      case removeCell (ChangeLimits 4) source t emptyChanges of"
    , "        Right out -> do"
    , "          print (removeChanged out)"
    , "          print (cellAt source (removeResult out) t == Air)"
    , "          print (fmap (map (\\r -> (zRangeLo (runRange r), zRangeHi (runRange r)))) (columnRuns defaultQueryLimits source (removeResult out) column range))"
    , "        Left e -> print e"
    , "      print (fmap (axisValue . occupiedLevel) (highestOccupied source emptyChanges column))"
    , "      case internSourceMaterials source emptyPalette of"
    , "        Right palette -> do"
    , "          print (paletteSize palette)"
    , "          case materialize 64 source emptyChanges palette emptyResident column range of"
    , "            Right (_, resident) -> print (map (\\s -> (segmentLength s, segmentPayloadBytes s)) (residentSegments resident column))"
    , "            Left e -> print e"
    , "        Left e -> print e"
    , "    _ -> putStrLn \"unexpected\""
    ]

supportedOutput ∷ [String]
supportedOutput =
  [ "Right 4611686018427387903"
  , "Left (AxisOutOfRange 4611686018427387904)"
  , "Left (UnsupportedCornerMask 16)"
  , "Just 2"
  , "Right (Just (0 % 1))"
  , "Left OutsideCellSquare"
  , "15"
  , "(-1,-2,15,31)"
  , "7"
  , "Interior"
  , "9"
  , "Right (Just (5 % 4))"
  , "\"DuplicateMaterialId 1 \\\"a\\\"\""
  , "Left (EmptyInterval 5 5)"
  , "Left EmptyMaterialId"
  , "(\"soil\",5)"
  , "True"
  , "True"
  , "Right [(-5,-3),(-3,-1),(-1,0),(0,1),(1,3)]"
  , "Just 0"
  , "2"
  , "[(5,8),(3,7)]"
  ]

-- | A client that reads the exact openings of the catalog, connects neighbors only
-- through real shared-face openings and keeps the point and ray queries beside them,
-- all through the public interface.
openingClient ∷ String
openingClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Geometry"
    , "import Hetoimasia.Terrain.Opening"
    , "import Hetoimasia.Terrain.Shape"
    , ""
    , "main :: IO ()"
    , "main = do"
    , "  let key n = either (error . show) id (mkCornerMask n >>= maybe (Left (UnsupportedCornerMask n)) Right . resolveCorner)"
    , "      ops = keyOpenings . key"
    , "      tile x y z = either (error . show) id (tileCoord x y z)"
    , "      faceArea ops face = sum [openingArea (portalOpening p) | p <- portalsOn face ops]"
    , "      areas a b = map connectionArea (connectCells (tile 0 0 0) a (tile 1 0 0) b)"
    , "  print (map (faceArea (ops 12)) cellFaces)"
    , "  print (length (cellComponents (ops 15)), length (cellComponents (ops 12)))"
    , "  print (areas (ops 12) (ops 3))"
    , "  print (areas (ops 12) (ops 15))"
    , "  print (map connectionArea (connectCells (tile 0 0 0) airOpenings (tile 1 1 0) airOpenings))"
    , "  print (classifyKeyPoint (key 15) (V3 (1/2) (1/2) (1/2)))"
    , "  print (fmap (fmap hitParameter . castKeyRay (key 15)) (mkRay (V3 (1/2) (1/2) 2) (V3 0 0 (-1))))"
    , "  print (rotateOpenings (turns 4) (ops 12) == ops 12)"
    , "  print (map componentIndex (cellComponents airOpenings))"
    ]

openingOutput ∷ [String]
openingOutput =
  [ "[1 % 1,1 % 1,1 % 2,0 % 1,1 % 2,0 % 1]"
  , "(0,1)"
  , "[1 % 4]"
  , "[]"
  , "[]"
  , "Interior"
  , "Right (Just (1 % 1))"
  , "True"
  , "[0]"
  ]

-- | A client that validates limits (a zero or unrepresentable figure is refused,
-- never clamped) and drives the model only through its public functions.
residencyClient ∷ String
residencyClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Coordinate (RegionCoord (..))"
    , "import Hetoimasia.Terrain.Residency"
    , ""
    , "main :: IO ()"
    , "main = do"
    , "  let spec0 = LimitsSpec 1000 192 2048 3 3 2 3 2 1 1 1 0 0 0"
    , "  putStrLn (either show (const \"valid\") (mkLimits spec0))"
    , "  putStrLn (either show (const \"valid\") (mkLimits spec0 {specLoadJobs = 0}))"
    , "  putStrLn (either show (const \"valid\") (mkLimits spec0 {specResidentBytes = limitCeiling + 1}))"
    , "  putStrLn (either show (const \"valid\") (mkLimits spec0 {specResidentBytes = 963}))"
    , "  case mkLimits spec0 of"
    , "    Left e -> print e"
    , "    Right limits -> do"
    , "      let (m1, r1) = step (newModel limits) (OpenArena (ArenaId 1) (Revision 0))"
    , "      putStrLn (either show (show . reportDecision) r1)"
    , "      case coverageBox 0 1 0 1 0 1 of"
    , "        Left e -> print e"
    , "        Right cov -> do"
    , "          let (m2, r2) = step m1 (SubmitQuery (RequestId 1) (ArenaId 1) (Revision 0) [RegionDemand (RegionCoord 0 0 0) cov False])"
    , "          case r2 of"
    , "            Right rep -> case reportDecision rep of"
    , "              Accepted a -> print (map fst (admissionJobs a))"
    , "              other -> print other"
    , "            Left e -> print e"
    , "          let l = bankLedger m2 ResidentBank"
    , "          print (ledgerOccupied l, ledgerReserved l)"
    , "          let (m3, r3) = step m2 (SubmitQuery (RequestId 2) (ArenaId 1) (Revision 0) [])"
    , "          putStrLn (either show (const \"accepted\") r3)"
    , "          print (m3 == m2)"
    ]

residencyOutput ∷ [String]
residencyOutput =
  [ "valid"
  , "LimitNotPositive FieldLoadJobs 0"
  , "LimitUnrepresentable FieldResidentBytes 1099511627777"
  , "BankBelowMinimum ResidentBank 974 963"
  , "ArenaOpened"
  , "[JobId 0]"
  , "(0,404)"
  , "Invalid EmptyDemand"
  , "True"
  ]

-- | A client that validates connectivity limits (a zero, unrepresentable or
-- inconsistent figure is refused by field, never clamped), refuses a resume
-- request outside the quantum, compiles the default flat source and reads the
-- component, exterior and range answers, and meets a typed refusal, all through
-- the public interface.
connectivityClient ∷ String
connectivityClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Connectivity"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Source"
    , ""
    , "main :: IO ()"
    , "main = do"
    , "  let spec0 = LimitsSpec 1000 2000 10 10 1000 8"
    , "  putStrLn (either show (const \"valid\") (mkConnectivityLimits spec0))"
    , "  putStrLn (either show (const \"valid\") (mkConnectivityLimits spec0 {specNodes = 0}))"
    , "  putStrLn (either show (const \"valid\") (mkConnectivityLimits spec0 {specQuantumSteps = 1025}))"
    , "  putStrLn (either show (const \"valid\") (mkConnectivityLimits spec0 {specPeakBytes = 999}))"
    , "  let definition = SourceSpec [\"soil\", \"stone\"] [CornerLayerSpec Nothing (Just (-3)) \"stone\" 15, CornerLayerSpec (Just (-3)) (Just 1) \"soil\" 15] []"
    , "  case (mkSource defaultSourceLimits definition, tileCoord 0 0 1, tileCoord 0 0 0) of"
    , "    (Right source, Right air, Right solid) -> do"
    , "      let start = startPreparation defaultConnectivityLimits source"
    , "      putStrLn (either show (const \"resumed\") (resumePreparation 0 start))"
    , "      putStrLn (either show (const \"resumed\") (resumePreparation 1025 start))"
    , "      case prepareConnectivity defaultConnectivityLimits source of"
    , "        Left e -> print e"
    , "        Right (c, stats) -> do"
    , "          print (statNodes (connectivityStats c), statRelations (connectivityStats c), workMaxQuantum stats <= 1024)"
    , "          print (lookupVoid c solid 0)"
    , "          print (lookupVoid c air 1)"
    , "          print (fmap (isExterior c) (componentOf c air))"
    , "          print (fmap keyParameters (componentOf c air))"
    , "          print (fmap length (componentRanges c =<< componentOf c air))"
    , "      case mkConnectivityLimits (LimitsSpec 16777216 50331648 1 262144 8388608 1024) of"
    , "        Left e -> print e"
    , "        Right one -> case prepareConnectivity one source of"
    , "          Left (Complexity r) -> print r"
    , "          _ -> putStrLn \"unexpected\""
    , "    _ -> putStrLn \"unexpected\""
    ]

connectivityOutput ∷ [String]
connectivityOutput =
  [ "valid"
  , "LimitNotPositive FieldNodes 0"
  , "LimitUnrepresentable FieldQuantumSteps 1025 1024"
  , "PeakBelowResult 999 1000"
  , "QuantumNotPositive 0"
  , "QuantumAboveLimit 1025 1024"
  , "(2,1,True)"
  , "NoVoid"
  , "NoSuchVoid"
  , "Just (Just True)"
  , "Just []"
  , "Just 2"
  , "Refusal {refusedResource = StructuralNodes, refusedNeeded = 2, refusedLimit = 1}"
  ]

-- | A client that stages a removal, applies its candidate, runs a discovery
-- batch and reads knowledge, all through the public interface.
discoveryClient :: String
discoveryClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Cell"
    , "import Hetoimasia.Terrain.Connectivity (defaultConnectivityLimits, prepareConnectivity)"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Discovery"
    , "import Hetoimasia.Terrain.Residency (ArenaId (..))"
    , "import Hetoimasia.Terrain.Source"
    , ""
    , "main :: IO ()"
    , "main = do"
    , "  let spec0 = DiscoverySpec 64 1000 100 100000 100000 100 100000 64"
    , "  putStrLn (either show (const \"valid\") (mkDiscoveryLimits spec0))"
    , "  putStrLn (either show (const \"valid\") (mkDiscoveryLimits spec0 {specBatchUpdates = 0}))"
    , "  putStrLn (either show (const \"valid\") (mkDiscoveryLimits spec0 {specBatchUpdates = 65}))"
    , "  putStrLn (either show (const \"valid\") (mkDiscoveryLimits spec0 {specInspectedRecords = 1}))"
    , "  let definition = SourceSpec [\"stone\"] [CornerLayerSpec Nothing (Just 0) \"stone\" 15] []"
    , "  case (mkSource defaultSourceLimits definition, tileCoord 0 0 (-1), tileCoord 0 0 (-2), tileCoord 3 3 (-3)) of"
    , "    (Right source, Right top, Right below, Right far) -> case prepareConnectivity defaultConnectivityLimits source of"
    , "      Left e -> print e"
    , "      Right (compiled, _) -> do"
    , "        let limits = defaultDiscoveryLimits"
    , "            env = mkEnv limits source compiled"
    , "            fresh = newRetained (ArenaId 1)"
    , "            allow = allowanceOf limits"
    , "        case stageRemoval env (retainedHeader fresh) (retainedProvider fresh) allow top of"
    , "          Right (Staged candidate) -> do"
    , "            print (candidateTerrain candidate, candidateKnowledge candidate, candidateFrontierOnly candidate, reportWrites (candidateReport candidate))"
    , "            case applyCandidate candidate fresh of"
    , "              Left e -> print e"
    , "              Right edited -> do"
    , "                print (pendingObligations (retainedHeader edited))"
    , "                print (observedValue (queryCell env (retainedProvider edited) top))"
    , "                putStrLn (either (const \"stale\") (const \"applied\") (applyCandidate candidate edited))"
    , "                case stepDiscovery env (retainedHeader edited) (retainedProvider edited) allow of"
    , "                  Right (Progress step halt) -> do"
    , "                    print (reportUpdates (candidateReport step), halt, candidateKnowledge step, length (reportNewlyKnown (candidateReport step)))"
    , "                    case applyCandidate step edited of"
    , "                      Left e -> print e"
    , "                      Right drained -> do"
    , "                        print (pendingObligations (retainedHeader drained))"
    , "                        let view t = fmap (\\k -> (cellSolid k, cellVoid k, presentation k)) (observedValue (queryCell env (retainedProvider drained) t))"
    , "                        print (view top)"
    , "                        print (view below)"
    , "                        print (view far)"
    , "                  other -> print other"
    , "          other -> print other"
    , "    _ -> putStrLn \"unexpected\""
    ]

-- | A shaft under open ground is plugged, one step at a time.
closureClient :: String
closureClient =
  unlines
    [ "module Main (main) where"
    , ""
    , "import Hetoimasia.Terrain.Cell"
    , "import Hetoimasia.Terrain.Changes (CellReplacement (..))"
    , "import Hetoimasia.Terrain.Connectivity (defaultConnectivityLimits, prepareConnectivity)"
    , "import Hetoimasia.Terrain.Coordinate"
    , "import Hetoimasia.Terrain.Discovery"
    , "import Hetoimasia.Terrain.Residency (ArenaId (..))"
    , "import Hetoimasia.Terrain.Shape (mkCornerMask)"
    , "import Hetoimasia.Terrain.Source"
    , ""
    , "main :: IO ()"
    , "main = do"
    , "  let definition = SourceSpec [\"stone\"] [CornerLayerSpec Nothing (Just 4) \"stone\" 15] [PatchSpec 2 2 (-3) 4 SpecAir]"
    , "  case (mkSource defaultSourceLimits definition, tileCoord 2 2 0, mkMaterialId \"stone\", mkCornerMask 15) of"
    , "    (Right source, Right plug, Right stone, Right block) -> case prepareConnectivity defaultConnectivityLimits source of"
    , "      Left e -> print e"
    , "      Right (compiled, _) -> do"
    , "        let env = mkEnv defaultDiscoveryLimits source compiled"
    , "            fresh = newRetained (ArenaId 1)"
    , "            header = retainedHeader fresh"
    , "            provider = retainedProvider fresh"
    , "            allow = allowanceOf defaultDiscoveryLimits"
    , "            candidate = closureCandidate header . backingProvider"
    , "            go backing = case stepClosure env header provider (backingProvider backing) allow of"
    , "              Right (ClosureAdvanced writes) -> go (applyWork writes backing)"
    , "              Right ClosureFinished -> case candidate backing of"
    , "                Left e -> print e"
    , "                Right c -> case applyCandidate c fresh of"
    , "                  Left e -> print e"
    , "                  Right cut -> print (fmap (== CornerSolid stone block) (observedValue (queryResolvedCell env (retainedProvider cut) plug)))"
    , "              other -> print other"
    , "        case beginClosure env header provider allow [CellReplacement plug Air (CornerSolid stone block)] of"
    , "          Right (ClosureBegun writes) -> do"
    , "            let begun = applyWork writes emptyBacking"
    , "            putStrLn (either show (const \"accepted\") (candidate begun))"
    , "            go begun"
    , "          other -> print other"
    , "    _ -> putStrLn \"unexpected\""
    ]

closureOutputs :: [String]
closureOutputs = ["ClosureNotFinished", "Right True"]

discoveryOutput :: [String]
discoveryOutput =
  [ "valid"
  , "LimitNotPositive FieldBatchUpdates 0"
  , "LimitUnrepresentable FieldBatchUpdates 65 64"
  , "LimitBelowProgress FieldInspectedRecords 1 198"
  , "(True,False,False,2)"
  , "1"
  , "Right (CellKnowledge {cellSolid = NoSolid, cellVoid = VoidUnknown})"
  , "stale"
  , "(6,HaltDrained,True,1)"
  , "0"
  , "Right (NoSolid,VoidKnown,Ordinary)"
  , "Right (SolidKnown,NoVoidHere,Ordinary)"
  , "Right (SolidUnknown,NoVoidHere,FullyUnknown)"
  ]
