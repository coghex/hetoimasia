-- | The terrain package's component specs, composed under one @Terrain@ group.
module Test.Terrain.Spec (spec) where

import Test.Hspec (Spec, describe)
import qualified Test.Terrain.ChunkSize as ChunkSize
import qualified Test.Terrain.Connectivity as Connectivity
import qualified Test.Terrain.ConnectivityBounds as ConnectivityBounds
import qualified Test.Terrain.Coordinate as Coordinate
import qualified Test.Terrain.Corner as Corner
import qualified Test.Terrain.CornerAdmission as CornerAdmission
import qualified Test.Terrain.Discovery as Discovery
import qualified Test.Terrain.DiscoveryNarrowing as DiscoveryNarrowing
import qualified Test.Terrain.DiscoveryClosure as DiscoveryClosure
import qualified Test.Terrain.DiscoveryFunction as DiscoveryFunction
import qualified Test.Terrain.DiscoveryChunks as DiscoveryChunks
import qualified Test.Terrain.DiscoveryReveal as DiscoveryReveal
import qualified Test.Terrain.DiscoveryReplacement as DiscoveryReplacement
import qualified Test.Terrain.DiscoveryRegion as DiscoveryRegion
import qualified Test.Terrain.Generated as Generated
import qualified Test.Terrain.Geometry as Geometry
import qualified Test.Terrain.Material as Material
import qualified Test.Terrain.Narrowing as Narrowing
import qualified Test.Terrain.Opacity as Opacity
import qualified Test.Terrain.Opening as Opening
import qualified Test.Terrain.Packed as Packed
import qualified Test.Terrain.Pockets as Pockets
import qualified Test.Terrain.Query as Query
import qualified Test.Terrain.Reference as Reference
import qualified Test.Terrain.Replacement as Replacement
import qualified Test.Terrain.Resident as Resident
import qualified Test.Terrain.Residency as Residency
import qualified Test.Terrain.ResidencyCamera as ResidencyCamera
import qualified Test.Terrain.ResidencyChain as ResidencyChain
import qualified Test.Terrain.ResidencyChunks as ResidencyChunks
import qualified Test.Terrain.ResidencyCycle as ResidencyCycle
import qualified Test.Terrain.ResidencyProperty as ResidencyProperty
import qualified Test.Terrain.ResidencyReserve as ResidencyReserve
import qualified Test.Terrain.Segment as Segment
import qualified Test.Terrain.Shape as Shape
import qualified Test.Terrain.StorageCompat as StorageCompat

spec ∷ Spec
spec = describe "Terrain" $ do
  Coordinate.spec
  Shape.spec
  Geometry.spec
  Corner.spec
  CornerAdmission.spec
  Opening.spec
  Reference.spec
  Material.spec
  Segment.spec
  Query.spec
  Generated.spec
  ChunkSize.spec
  Pockets.spec
  Narrowing.spec
  Replacement.spec
  Packed.spec
  Connectivity.spec
  ConnectivityBounds.spec
  Discovery.spec
  DiscoveryRegion.spec
  DiscoveryNarrowing.spec
  DiscoveryReplacement.spec
  DiscoveryClosure.spec
  DiscoveryFunction.spec
  DiscoveryChunks.spec
  DiscoveryReveal.spec
  Resident.spec
  Residency.spec
  ResidencyCycle.spec
  ResidencyProperty.spec
  ResidencyChunks.spec
  ResidencyCamera.spec
  ResidencyChain.spec
  ResidencyReserve.spec
  Opacity.spec
  StorageCompat.spec
