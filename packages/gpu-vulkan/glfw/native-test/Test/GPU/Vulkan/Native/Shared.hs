{-# LANGUAGE OverloadedRecordDot #-}

-- | The initial required profile over the shared roots: #219's controller, run
-- through the fixture.
--
-- Every example shows which identity ran each native step from the calls
-- themselves, recorded where they ran: the instance, its messenger, the device
-- and every surface's destruction on the graphics owner's thread; every
-- surface's creation, and every dispatched operation, on the process main
-- thread. Each example's windows and targets are its own and are closed inside
-- it; the roots are shared, so a later example's target lands on the device an
-- earlier one caused to be created. What only the release of the roots can
-- show — their destruction order and the capture's final verdict — is checked
-- by the run once the session has been released, after Hspec has finished
-- ("Main").
module Test.GPU.Vulkan.Native.Shared (spec) where

import Control.Concurrent (isCurrentThreadBound, myThreadId)
import Control.Concurrent.STM (atomically)
import Control.Exception (bracket)
import Control.Monad (when)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified System.Info as Info
import Test.Hspec (Spec, describe, expectationFailure, it, shouldBe, shouldNotBe, shouldSatisfy)

import Hetoimasia.GLFW.Command (setWindowSizeCommand, showWindowCommand)
import Hetoimasia.GLFW.Window (Attribute (Observed), ContentScale (..), observedContentScale, observedFramebufferExtent, observedLogicalExtent)
import qualified Hetoimasia.GLFW.Window as Window
import Hetoimasia.GPU.Vulkan.GLFW.Internal.Controller (noteVulkanSwapchainResult)
import Hetoimasia.GPU.Vulkan.Native.Generations
  ( GenerationStanding (..)
  , GenerationView (..)
  , SwapchainResult (..)
  , TargetCondition (..)
  , TargetGenerationsView (..)
  )
import Hetoimasia.GPU.Vulkan.Native.Presentation
  ( GenerationPlan (..)
  , SurfaceExtent (..)
  , SurfaceFormat (..)
  , colorSpaceSrgbNonlinear
  , formatB8G8R8A8Srgb
  , formatR8G8B8A8Srgb
  , presentModeFifo
  )

import Hetoimasia.GLFW.Window (WindowId)
import Hetoimasia.GPU.Model.Identity (TargetClass (..))
import Hetoimasia.GPU.Vulkan.GLFW
  ( Readiness (..)
  , VulkanHandover (..)
  , VulkanHost (..)
  , endVulkanGenerationUse
  , replaceVulkanSurfaces
  , handOverVulkanTarget
  , readReadiness
  , readVulkanGenerations
  , readVulkanRoots
  , readVulkanTargets
  , useVulkanGeneration
  )
import Hetoimasia.GPU.Vulkan.Native.Roots (RootStanding (..), RootTargetView (..), RootsView (..))
import Hetoimasia.GLFW.Window (observedRevision)
import Hetoimasia.Runtime.GLFW (GraphicsService, TargetStanding (..), graphicsAttachment, publishGraphicsObservation, readTargetStanding, windowRenderEligibility)
import Test.GPU.Vulkan.Native.Fixture
import Test.GPU.Vulkan.Native.Consent (Consent (..))
import Test.Vulkan.Proof.Interop (glfwPlatform, osThread)
import Test.Vulkan.Proof.Roots (NativeCall (..))

spec ∷ Fixture → Spec
spec fixture = describe "the shared roots" $ do
  -- First, so every later shared example is known to run on the backend the
  -- consent asked for: under the isolated compositor's consent the session
  -- requests Wayland by name, and an X11 or XWayland session never stands in.
  it "entered GLFW on the backend the run's consent names, before any example renders" $ do
    selected ← onMain fixture (\_ → glfwPlatform)
    either (\_ → pure ()) (\consent → selected `shouldBe` expectedPlatform consent) (fixtureConsent fixture)

  it "runs every dispatched operation on the process main thread that entered the session" $ do
    example ← myThreadId
    (thread, bound, os) ← onMain fixture (\_ → (,,) <$> myThreadId <*> isCurrentThreadBound <*> osThread)
    thread `shouldBe` fixtureMainThread fixture
    thread `shouldNotBe` example
    bound `shouldBe` True
    os `shouldBe` mainOsThread fixture

  it "creates the instance and its explicit messenger on the graphics owner's thread, never the main thread" $ do
    vulkan ← sharedHost fixture
    readiness ← awaitWithin 10 "the owner's startup" (settled <$> readReadiness (vulkanController vulkan))
    readiness `shouldBe` RootsReady
    calls ← nativeCalls fixture
    let created = [call | call ← calls, call.callName `elem` ["vkCreateInstance", "vkCreateDebugUtilsMessengerEXT"]]
    map (.callName) created `shouldBe` ["vkCreateInstance", "vkCreateDebugUtilsMessengerEXT"]
    ownerThreads calls created
    [call.callRaised | call ← created] `shouldBe` [Nothing, Nothing]

  it "hands two windows over as required targets on one shared device, and keeps the roots live when the first-created closes" $ do
    vulkan ← sharedHost fixture
    first ← createWindow fixture "hetoimasia VK-8 first"
    second ← createWindow fixture "hetoimasia VK-8 second"
    _ ← handOver fixture vulkan first
    secondService ← handOver fixture vulkan second
    before ← atomically (readVulkanRoots (vulkanController vulkan))
    targets ← atomically (readVulkanTargets (vulkanController vulkan))
    before.viewDevice `shouldBe` RootLive
    length before.viewTargets `shouldBe` 2
    length targets `shouldBe` 2
    calls ← nativeCalls fixture
    -- Surface creation is GLFW's, on the main thread; the device is the
    -- owner's, and there is one for the whole session.
    let surfaces = [call | call ← calls, call.callName == "glfwCreateWindowSurface"]
    length surfaces `shouldSatisfy` (>= 2)
    [call.callOsThread | call ← surfaces] `shouldSatisfy` all (== mainOsThread fixture)
    let devices = [call | call ← calls, call.callName == "vkCreateDevice"]
    length devices `shouldBe` 1
    ownerThreads calls devices
    -- The device offers debug-utils naming, so the device, its queue and each surface
    -- were named, on the owner's thread and with every call returning.
    let naming = [call | call ← calls, call.callName `elem` ["vkGetDeviceQueue", "vkSetDebugUtilsObjectNameEXT"]]
    length [() | call ← naming, call.callName == "vkSetDebugUtilsObjectNameEXT"] `shouldSatisfy` (>= 4)
    ownerThreads calls naming
    [call.callRaised | call ← naming] `shouldSatisfy` all (== Nothing)

    closeWindow fixture first
    after ← atomically (readVulkanRoots (vulkanController vulkan))
    after.viewInstance `shouldBe` RootLive
    after.viewDevice `shouldBe` RootLive
    length after.viewTargets `shouldBe` 1
    standing vulkan secondService `shouldReturnJust` TargetUsable
    -- The closed window's surface went on the owner's thread.
    retired ← nativeCalls fixture
    let destroyed = [call | call ← retired, call.callName == "vkDestroySurfaceKHR"]
    destroyed `shouldSatisfy` (not . null)
    ownerThreads retired destroyed
    closeWindow fixture second

  it "builds a generation on the owner's thread from the surface's extent and the profile's format, the framebuffer's pixels rather than the window's size" $ do
    vulkan ← sharedHost fixture
    window ← createWindow fixture "hetoimasia VK-10 generation"
    commandWindow fixture "showing the window" (showWindowCommand window)
    service ← handOver fixture vulkan window
    _ ← publishObservation fixture service window
    view ← awaitGeneration vulkan service (const True)
    observation ← readObservation fixture window
    Just generation ← pure (activeOf view)
    let plan = viewPlan generation
        extent = planExtent plan
    planFormat plan `shouldSatisfy` (`elem` [SurfaceFormat formatB8G8R8A8Srgb colorSpaceSrgbNonlinear, SurfaceFormat formatR8G8B8A8Srgb colorSpaceSrgbNonlinear])
    planPresentMode plan `shouldBe` presentModeFifo
    length (viewImageViews generation) `shouldBe` length (viewImages generation)
    -- The swapchain is the framebuffer's size in physical pixels, which on a
    -- Retina display is twice the window's.
    Observed framebuffer ← pure (observedFramebufferExtent observation)
    Observed logical ← pure (observedLogicalExtent observation)
    Observed scale ← pure (observedContentScale observation)
    (extentWidth extent, extentHeight extent) `shouldBe` (fromIntegral (Window.extentWidth framebuffer), fromIntegral (Window.extentHeight framebuffer))
    putStrLn
      ( "    VK-10 generation: "
          <> show (extentWidth extent)
          <> "x"
          <> show (extentHeight extent)
          <> " from "
          <> show (planExtentSource plan)
          <> ", window "
          <> show (Window.extentWidth logical)
          <> "x"
          <> show (Window.extentHeight logical)
          <> " at content scale "
          <> show (scaleX scale)
          <> ", "
          <> show (length (viewImages generation))
          <> " images of format "
          <> show (surfaceFormat (planFormat plan))
      )
    when (Info.os == "darwin") $ do
      scaleX scale `shouldSatisfy` (> 1)
      Window.extentWidth framebuffer `shouldBe` round (fromIntegral (Window.extentWidth logical) * scaleX scale)
      Window.extentWidth framebuffer `shouldNotBe` Window.extentWidth logical
    calls ← nativeCalls fixture
    ownerThreads calls [call | call ← calls, call.callName `elem` ["vkCreateSwapchainKHR", "vkGetSwapchainImagesKHR", "vkCreateImageView"]]
    closeWindow fixture window
    -- Its views and swapchain went before its surface, on the owner's thread.
    after ← nativeCalls fixture
    let named = map (.callName) after
        lastIndex name = last [index | (index, called) ← zip [0 ∷ Int ..] named, called == name]
    lastIndex "vkDestroyImageView" `shouldSatisfy` (< lastIndex "vkDestroySwapchainKHR")
    lastIndex "vkDestroySwapchainKHR" `shouldSatisfy` (< lastIndex "vkDestroySurfaceKHR")
    ownerThreads after [call | call ← after, call.callName `elem` ["vkDestroyImageView", "vkDestroySwapchainKHR"]]

  it "replaces a generation after a resize through the main-thread dispatch, retiring the old one only after its hold ends" $ do
    vulkan ← sharedHost fixture
    let controller = vulkanController vulkan
    window ← createWindow fixture "hetoimasia VK-10 resize"
    commandWindow fixture "showing the window" (showWindowCommand window)
    service ← handOver fixture vulkan window
    _ ← publishObservation fixture service window
    first ← awaitGeneration vulkan service (const True)
    Just old ← pure (activeOf first)
    -- The hold ends however this part ends: one left behind by a failure would
    -- keep the old generation, and the shared session could not end.
    let hold = atomically (useVulkanGeneration controller (viewGeneration old)) >>= either (fail . show) pure
    before ← bracket hold (atomically . endVulkanGenerationUse controller) $ \_ → do
      before ← destroyedSwapchains
      let asked = Window.Extent 240 180
      commandWindow fixture "resizing the window" (setWindowSizeCommand window asked)
      -- The command's end is not the resize's: an X11 window manager applies it
      -- later. The observation that shows it is both the one published to the
      -- owner and the one the replacement is compared with.
      resized ← awaitObservation fixture "the window's resize to 240x180" window ((== Observed asked) . observedLogicalExtent)
      _ ← publishObserved fixture service resized
      Observed framebuffer ← pure (observedFramebufferExtent resized)
      second ← awaitGeneration vulkan service (\view → viewActive view /= Just (viewGeneration old))
      Just new ← pure (activeOf second)
      let extent = planExtent (viewPlan new)
      (extentWidth extent, extentHeight extent) `shouldBe` (fromIntegral (Window.extentWidth framebuffer), fromIntegral (Window.extentHeight framebuffer))
      -- The old generation was handed over and retired, and it is still owned:
      -- its hold has not ended, so its swapchain has not been destroyed.
      lookup (viewGeneration old) [(viewGeneration each, (viewStanding each, viewHandedOver each, isJust (viewSwapchain each))) | each ← viewGenerations second]
        `shouldBe` Just (GenerationRetiredHeld, True, True)
      destroyedSwapchains `shouldReturn'` before
      pure before
    _ ← awaitWithin 10 "the old generation's destruction" $
      readVulkanGenerations controller (graphicsAttachment service) >>= \case
        Just view | viewGeneration old `notElem` map viewGeneration (viewGenerations view) → pure (Just ())
        _ → pure Nothing
    after ← destroyedSwapchains
    after `shouldBe` before + 1
    calls ← nativeCalls fixture
    ownerThreads calls [call | call ← calls, call.callName `elem` ["vkCreateSwapchainKHR", "vkDestroySwapchainKHR", "vkDestroyImageView"]]
    closeWindow fixture window

  it "replaces a lost surface through the bridge on the main thread under the same attachment, leaving another window's target presenting" $ do
    vulkan ← sharedHost fixture
    let controller = vulkanController vulkan
    first ← createWindow fixture "hetoimasia VK-14 lost"
    second ← createWindow fixture "hetoimasia VK-14 healthy"
    commandWindow fixture "showing the first window" (showWindowCommand first)
    commandWindow fixture "showing the second window" (showWindowCommand second)
    lost ← handOver fixture vulkan first
    healthy ← handOver fixture vulkan second
    _ ← publishObservation fixture lost first
    _ ← publishObservation fixture healthy second
    before ← awaitGeneration vulkan lost (const True)
    healthyBefore ← awaitGeneration vulkan healthy (const True)
    targetsBefore ← atomically (readVulkanTargets controller)
    Just old ← pure (activeOf before)
    callsBefore ← length <$> nativeCalls fixture
    -- An acquisition on the owner's thread would report this; the report
    -- wakes nothing from here, so the owner is taken a round.
    atomically (noteVulkanSwapchainResult controller (viewGeneration old) SwapchainSurfaceLost) >>= (`shouldBe` True)
    _ ← nudge first lost
    _ ← awaitWithin 10 "the replacement request" $
      readVulkanGenerations controller (graphicsAttachment lost) >>= \case
        Just view | viewCondition view == SurfaceReplacing → pure (Just ())
        _ → pure Nothing
    created ← onMain fixture replaceVulkanSurfaces
    created `shouldBe` 1
    after ← awaitGeneration vulkan lost (\view → viewActive view /= Just (viewGeneration old))
    Just new ← pure (activeOf after)
    viewHandedOver new `shouldBe` False
    targetsAfter ← atomically (readVulkanTargets controller)
    -- The same attachment is the same target, on a new surface; the other is
    -- untouched.
    let targetOf service targets = [(targetViewIdentity view, targetViewSurface view) | (attachment, view) ← targets, attachment == graphicsAttachment service]
    map fst (targetOf lost targetsAfter) `shouldBe` map fst (targetOf lost targetsBefore)
    map snd (targetOf lost targetsAfter) `shouldSatisfy` (/= map snd (targetOf lost targetsBefore))
    targetOf healthy targetsAfter `shouldBe` targetOf healthy targetsBefore
    healthyAfter ← awaitGeneration vulkan healthy (const True)
    viewActive healthyAfter `shouldBe` viewActive healthyBefore
    standing vulkan healthy `shouldReturnJust` TargetUsable
    -- The lost surface went on the owner's thread before the replacement was
    -- created on the main one, which the owner then checked and built on.
    full ← nativeCalls fixture
    let calls = drop callsBefore full
        named = map (.callName) calls
        -- Absent is after everything, which fails every comparison below.
        firstIndex name = case [index | (index, called) ← zip [0 ∷ Int ..] named, called == name] of
          index : _ → index
          [] → maxBound
    firstIndex "vkDestroySwapchainKHR" `shouldSatisfy` (< firstIndex "vkDestroySurfaceKHR")
    firstIndex "vkDestroySurfaceKHR" `shouldSatisfy` (< firstIndex "glfwCreateWindowSurface")
    firstIndex "glfwCreateWindowSurface" `shouldSatisfy` (< firstIndex "vkGetPhysicalDeviceSurfaceSupportKHR")
    firstIndex "vkGetPhysicalDeviceSurfaceSupportKHR" `shouldSatisfy` (< firstIndex "vkCreateSwapchainKHR")
    [call.callOsThread | call ← calls, call.callName == "glfwCreateWindowSurface"] `shouldSatisfy` all (== mainOsThread fixture)
    ownerThreads full [call | call ← calls, call.callName `elem` ["vkDestroySurfaceKHR", "vkGetPhysicalDeviceSurfaceSupportKHR", "vkCreateSwapchainKHR"]]
    [call.callRaised | call ← calls] `shouldSatisfy` all (== Nothing)
    closeWindow fixture first
    closeWindow fixture second

  it "serves a later example's target from the same device" $ do
    vulkan ← sharedHost fixture
    window ← createWindow fixture "hetoimasia VK-8 later"
    _ ← handOver fixture vulkan window
    view ← atomically (readVulkanRoots (vulkanController vulkan))
    view.viewDevice `shouldBe` RootLive
    calls ← nativeCalls fixture
    length [() | call ← calls, call.callName == "vkCreateDevice"] `shouldBe` 1
    closeWindow fixture window
  where
    settled = \case
      RootsPending → Nothing
      other → Just other
    -- Every call ran on one Haskell thread that is not the main one, and off
    -- the main OS thread. The owner is one serialized Haskell thread, not a
    -- promise of OS-thread affinity, so only the main thread is excluded.
    destroyedSwapchains = length . filter ((== "vkDestroySwapchainKHR") . (.callName)) <$> nativeCalls fixture
    -- Republish a window's unchanged observation at a revision above any
    -- published, which takes the owner a round.
    nudge window service = do
      observation ← readObservation fixture window
      onMain fixture $ \host →
        publishGraphicsObservation (vulkanGraphicsOwner host) service (observedRevision observation + 1000) observation (windowRenderEligibility observation) Nothing
    shouldReturn' action expected = action >>= (`shouldBe` expected)
    ownerThreads all' calls = do
      let owner = [call.callHaskellThread | call ← all', call.callName == "vkCreateInstance"]
      calls `shouldSatisfy` (not . null)
      [call.callHaskellThread | call ← calls] `shouldSatisfy` all (`elem` owner)
      [call.callHaskellThread | call ← calls] `shouldSatisfy` all (/= fixtureMainThread fixture)
      [call.callOsThread | call ← calls] `shouldSatisfy` all (/= mainOsThread fixture)

-- | Wait until the target's generations are presenting on an active
-- generation the predicate accepts.
awaitGeneration ∷ VulkanHost () → GraphicsService → (TargetGenerationsView → Bool) → IO TargetGenerationsView
awaitGeneration vulkan service accepted =
  awaitWithin 10 "the target's generation" $
    readVulkanGenerations (vulkanController vulkan) (graphicsAttachment service) >>= \case
      Just view | viewCondition view == Presenting, accepted view → pure (Just view)
      _ → pure Nothing

activeOf ∷ TargetGenerationsView → Maybe GenerationView
activeOf view = viewActive view >>= \active → lookup active [(viewGeneration each, each) | each ← viewGenerations view]

-- | Hand a window over as a required target on the main thread, and wait for
-- the owner to admit it.
handOver ∷ Fixture → VulkanHost () → WindowId → IO GraphicsService
handOver fixture vulkan window =
  onMain fixture (\host → handOverVulkanTarget host window RequiredTarget) >>= \case
    VulkanTargetHandedOver service → do
      admitted ←
        awaitWithin 10 "the target's admission" $
          readTargetStanding (vulkanGraphicsOwner vulkan) (graphicsAttachment service) >>= \case
            Nothing → pure Nothing
            Just TargetConstructing → pure Nothing
            Just other → pure (Just other)
      admitted `shouldBe` TargetUsable
      pure service
    other → do
      expectationFailure ("the window was not handed over: " <> show other)
      fail "unreachable"

standing ∷ VulkanHost () → GraphicsService → IO (Maybe TargetStanding)
standing vulkan service = atomically (readTargetStanding (vulkanGraphicsOwner vulkan) (graphicsAttachment service))

shouldReturnJust ∷ (Eq a, Show a) ⇒ IO (Maybe a) → a → IO ()
shouldReturnJust action expected = action >>= (`shouldBe` Just expected)

-- | The platform GLFW selects for a run's consent: Wayland only when the
-- isolated compositor's consent requested it, and otherwise this platform's
-- own backend.
expectedPlatform ∷ Consent → Text
expectedPlatform = \case
  IsolatedWayland _ → "wayland"
  _ | Info.os == "darwin" → "cocoa"
    | otherwise → "x11"
