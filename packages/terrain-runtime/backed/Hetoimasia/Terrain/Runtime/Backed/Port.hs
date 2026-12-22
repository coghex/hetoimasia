-- | What the terrain service needs to keep its arenas' private files (TRA-22): the worker
-- group the storage backend's two workers start in, the backend's validated configuration
-- (the qualified filesystems and the headroom), the directory the files are created in, and
-- the native adapter.
--
-- The application assembly chooses the group and the directory; the service runs the backend
-- inside its own scope ('Hetoimasia.Terrain.Runtime.withTerrainService'), so the backend
-- outlives every arena and the owner. 'storagePort' is the production adapter; this
-- package's suite builds a port with a seam that injects faults at the native boundary
-- (the constructor is visible only to the package's own private libraries and suite).
module Hetoimasia.Terrain.Runtime.Backed.Port
  ( StoragePort (..)
  , storagePort

    -- * Exact corner contents
  , ExactPort (..)
  , noExactCorners
  ) where

import Control.Concurrent.STM (STM)
import Data.ByteString (ByteString)
import Data.Text (Text)
import Hetoimasia.Foundation.Worker (WorkerGroup)
import Hetoimasia.Terrain.Cell (Cell)
import Hetoimasia.Terrain.Coordinate (TileCoord)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (Seam, productionSeam)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (StorageConfig)
import Hetoimasia.Terrain.Runtime.Store.Internal.Format (ExactCorners (..))
import Hetoimasia.Terrain.Runtime.Store.Internal.Plan (CapacityWhy)

data StoragePort = StoragePort
  { spGroup ∷ !WorkerGroup
  , spConfig ∷ !StorageConfig
  , -- | The directory, as the bytes the platform names it by (no implicit current directory).
    spDirectory ∷ !ByteString
  , spSeam ∷ !Seam
  , -- | For tests: a reason here makes the store's answer to the owner's next step of a live build
    -- 'Hetoimasia.Terrain.Runtime.Store.Internal.Model.BuildExhausted' with it. It exists because a build begins only with
    -- room for the largest transaction, which no scene of a test's size outgrows.
    spBuildRefusal ∷ !(STM (Maybe CapacityWhy))
  , -- | What the service does with exact corner contents: nothing, in production.
    spExact ∷ !ExactPort
  }

-- | How a service takes exact corner contents. No client can set it: the public service has no opt-in yet, so only this package's suite
-- builds anything but 'noExactCorners'.
data ExactPort = ExactPort
  { exactFunded ∷ !Bool
  -- ^ Whether the service sets aside what arenas that hold them take, checked when it is built. It permits nothing by itself: an
  -- ordinary arena of a funded service is charged and refused as in any other.
  , exactArena ∷ !(Text → ExactCorners)
  -- ^ Whether the function arena opened under this name may hold them: its store's permission ('siExactCorners'), fixed at its open. An
  -- open that asks for it of a service that does not fund it is refused.
  , exactCell ∷ !(TileCoord → Cell → Cell)
  -- ^ For tests: the cell an entry of a replacement stands for in such an arena, whose public requests cannot name exact corner contents.
  -- The request is admitted, reserved, planned and published as any other.
  }

-- | Production: no service funds exact corner contents and no arena holds them.
noExactCorners ∷ ExactPort
noExactCorners = ExactPort False (const RefuseExactCorners) (const id)

-- | The production port: the platform's native adapter.
storagePort ∷ WorkerGroup → StorageConfig → ByteString → StoragePort
storagePort group config directory = StoragePort group config directory productionSeam (pure Nothing) noExactCorners
