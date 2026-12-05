-- | The private records of a closure's preparation as a store's codec writes and reads them.
--
-- "Hetoimasia.Terrain.Discovery" makes and reads these records and exports them without their
-- constructors. A codec builds them from stored bytes and refuses a value out of its range. What a
-- provider of these records is trusted to serve is the package contract's rule, in its README's
-- "Missing data and replay".
module Hetoimasia.Terrain.Discovery.Stored
  ( WorkRecord (..)
  , ClosureProgress (..)
  , Phase (..)
  , Open (..)
  , Piece (..)
  , Tally (..)
  , BoxKey (..)
  ) where

import Hetoimasia.Terrain.Internal.Discovery.Grid (BoxKey (..))
import Hetoimasia.Terrain.Internal.Discovery.Work (ClosureProgress (..), Open (..), Phase (..), Piece (..), Tally (..), WorkRecord (..))
