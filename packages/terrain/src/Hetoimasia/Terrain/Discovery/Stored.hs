-- | The private records of a closure's preparation as a store's codec writes and reads them.
--
-- "Hetoimasia.Terrain.Discovery" makes and reads these records and exports them without their
-- constructors, so a caller can keep them and serve them but not change one: a preparation says it
-- is complete only once its last step was taken. A codec has to build them from stored bytes. What
-- it builds is used as it was written, so it is the codec that refuses a value out of its range.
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
