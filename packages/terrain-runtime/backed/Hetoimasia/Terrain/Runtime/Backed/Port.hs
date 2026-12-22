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
  ) where

import Control.Concurrent.STM (STM)
import Data.ByteString (ByteString)
import Hetoimasia.Foundation.Worker (WorkerGroup)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Native (Seam, productionSeam)
import Hetoimasia.Terrain.Runtime.Storage.Internal.Types (StorageConfig)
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
  , -- | For tests: true plans an edit that has its chunks analysed in hand without them, as an owner that lost one would. It exists because
    -- an edit is never offered before every chunk it needs is analysed, so the defect a missing one is has no other way to be shown.
    spGroundWithheld ∷ !(STM Bool)
  }

-- | The production port: the platform's native adapter.
storagePort ∷ WorkerGroup → StorageConfig → ByteString → StoragePort
storagePort group config directory = StoragePort group config directory productionSeam (pure Nothing) (pure False)
