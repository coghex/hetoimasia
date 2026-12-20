-- | The owner's decisions of when a pinned read starts and of what a regional copy's build does where it waits, as pure functions
-- of the facts they are decided from. The service reads the facts in the transaction that acts on the answer
-- ("Hetoimasia.Terrain.Runtime.Internal.Backed"), and this package's suite states the decisions as plain data.
--
-- State, owner, thread, lifetime: none; every function is pure.
module Hetoimasia.Terrain.Runtime.Backed.Reads
  ( -- * The line of reads
    ReadStart (..)
  , ReadFacts (..)
  , readStartOf
  , pinToSpare

    -- * A regional copy
  , CopyStanding (..)
  , CopyPart (..)
  , CopyMove (..)
  , copyMove
  , copyMayStart
  ) where

import Data.Word (Word64)

-- | Whether a pinned read starts now, waits with its work kept, or is gone.
data ReadStart = StartNow | StartWait | StartGone
  deriving stock (Eq, Show)

-- | What decides whether a read can start: whether it is still to start (its arena live, its work not ended, its read not in flight),
-- whether its arena has a reader pin for it ('pinToSpare'), and whether the edit bank has the pin's credit. The fields are lazy: what
-- an earlier one decides, a later one is not worked out for.
data ReadFacts = ReadFacts
  { readIsLive ∷ Bool
  , readHasPin ∷ Bool
  , readHasCredit ∷ Bool
  }
  deriving stock (Eq, Show)

-- | THE ONE DECISION OF A PINNED READ'S START, given whether reads are held, the read's own facts and those of each read waiting in
-- the line ahead of it. It is gone when it is not live. It waits while reads are held, while it does not fit, or while a read ahead
-- of it could start; a read ahead that is gone or cannot start holds back none. Otherwise it starts.
readStartOf ∷ Bool → ReadFacts → [ReadFacts] → ReadStart
readStartOf held mine ahead
  | not (readIsLive mine) = StartGone
  | held || not (fits mine) || any (\r → readIsLive r && fits r) ahead = StartWait
  | otherwise = StartNow
  where
    fits r = readHasPin r && readHasCredit r

-- | Whether an arena has a reader pin for a read, given the pins it may have and those taken. For the build of a function arena's copy,
-- given how many of those taken are such builds', one pin must be left that no such build holds, its own counted: what a pinned
-- build waits for can itself need a pin.
pinToSpare ∷ Int → Int → Maybe Int → Bool
pinToSpare cap taken builds = taken < cap && maybe True (\n → n + 1 < cap) builds

-- | Where a regional copy's request stands: whether it is still pending, its build's pinned store version and the build's present part,
-- if it has a build, whether its arena owes maintenance before any other work of the writer's slot, and the arena's committed store
-- version.
data CopyStanding = CopyStanding
  { copyPending ∷ !Bool
  , copyBuild ∷ !(Maybe (Word64, CopyPart))
  , copyMaintenanceOwed ∷ !Bool
  , copyCommitted ∷ !Word64
  }
  deriving stock (Eq, Show)

-- | What the part of its work a build is in has of what it needs.
data CopyPart
  = -- | Everything: it can go on. Always so over a recipe.
    PartServed
  | -- | Its chunks are on their way, or the hand is another's or still being filled.
    PartWaits
  | -- | Its ask for its chunks was refused for room, and is made again when room is freed.
    PartRefused
  deriving stock (Eq, Show)

data CopyMove
  = -- | It has no build: it is a read waiting to start, under 'readStartOf' alone.
    CopyStarts
  | CopyGoesOn
  | -- | The build keeps its pin and waits.
    CopyWaits
  | -- | The build ends, giving up its pin, what it copied, its ask and the hand; its request is a read waiting to start again.
    CopyLetsGo
  | -- | The request has ended.
    CopyGone
  deriving stock (Eq, Show)

-- | THE ONE DECISION of what a regional copy does next. A build lets go exactly when its ask was refused for room, its arena owes
-- maintenance first, and it pinned a store version older than the committed one: then its pin may be what holds that maintenance up,
-- and the work behind the maintenance what holds the room. A build pinned at the committed version holds no page back, so it keeps
-- its pin and waits for room, whatever the arena owes. A request whose build let go starts again whatever the arena owes.
copyMove ∷ CopyStanding → CopyMove
copyMove standing
  | not (copyPending standing) = CopyGone
  | otherwise = case copyBuild standing of
      Nothing → CopyStarts
      Just (_, PartServed) → CopyGoesOn
      Just (_, PartWaits) → CopyWaits
      Just (pinned, PartRefused)
        | copyMaintenanceOwed standing && pinned < copyCommitted standing → CopyLetsGo
        | otherwise → CopyWaits

-- | Whether a copy's build is a read still to start, as the line of reads asks of every read ('readIsLive').
copyMayStart ∷ CopyStanding → Bool
copyMayStart standing = copyMove standing == CopyStarts
