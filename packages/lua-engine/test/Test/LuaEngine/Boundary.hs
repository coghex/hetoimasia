-- | The package and import boundary, read from the Cabal description and the
-- imports rather than from what the examples happened to run: the library
-- depends on the foundation's time values, the content package, the Lua host and
-- its runtime and base libraries only, its manifest and profile import nothing
-- that performs IO, its behavior selection imports only the Lua host's and
-- runtime's public modules, its boot checkpoint imports only the content
-- package's public modules (and reads only through them), it exposes four
-- modules, needs no GLFW, Vulkan, console, sample or game package, and is listed
-- by the ordinary and CPU projects and not by the Vulkan project (LFE-22 wires
-- that). Its request, data, modules, texture, scene, facade and session sublibraries are each held to their own
-- dependencies and public imports; the scene one imports no oracle, which is the suite's.
module Test.LuaEngine.Boundary (spec) where

import Control.Monad (filterM)
import Data.Char (isSpace)
import Data.List (isInfixOf, isPrefixOf, nub, sort)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath (takeExtension, takeFileName, (</>))
import Test.Hspec

cabalName ∷ FilePath
cabalName = "hetoimasia-lua-engine.cabal"

-- | The directory above the working directory that holds this file.
above ∷ FilePath → IO FilePath
above name = search "." (10 ∷ Int)
  where
    search _ 0 = fail (name <> " was not found above the working directory")
    search directory budget = do
      here ← doesFileExist (directory </> name)
      if here then pure directory else search (directory </> "..") (budget - 1)

trim ∷ String → String
trim = dropWhile isSpace . reverse . dropWhile isSpace . reverse

-- | The lines of the stanza with this header.
stanzaBody ∷ String → IO [String]
stanzaBody header = do
  root ← above cabalName
  description ← readFile (root </> cabalName)
  case dropWhile (/= header) (lines description) of
    [] → fail ("the cabal description has no `" <> header <> "` stanza")
    (_ : rest) → pure (takeWhile indented rest)
  where
    indented line = null (trim line) || " " `isPrefixOf` line

-- | The entries of a list field of the stanza: the indented lines after the
-- field's name, up to the next field.
fieldEntries ∷ String → String → IO [String]
fieldEntries header field = do
  body ← stanzaBody header
  pure
    [ name
    | line ← takeWhile (not . endOfField) (drop 1 (dropWhile ((/= field) . trim) body))
    , let name = trim (takeWhile (\character → character /= ' ' && character /= ',') (trim line))
    , not (null name)
    ]
  where
    endOfField line = not (null (trim line)) && not ("        " `isPrefixOf` line)

-- | Every Haskell source under a directory of the package.
sourcesUnder ∷ FilePath → IO [FilePath]
sourcesUnder directory = do
  root ← above cabalName
  walk (root </> directory)
  where
    walk path = do
      entries ← listDirectory path
      let paths = map (path </>) entries
      subdirectories ← filterM doesDirectoryExist paths
      files ← filterM doesFileExist paths
      nested ← mapM walk subdirectories
      pure ([file | file ← files, takeExtension file == ".hs"] <> concat nested)

-- | The modules a source file imports.
importsOf ∷ FilePath → IO [String]
importsOf path = do
  contents ← readFile path
  pure
    [ moduleName
    | line ← lines contents
    , "import " `isPrefixOf` line
    , moduleName ← take 1 (filter (`notElem` ["qualified", "safe"]) (words (drop (length ("import " ∷ String)) line)))
    ]

importedBy ∷ [FilePath] → IO [(String, String)]
importedBy sources = concat <$> mapM (\path → map ((,) (takeFileName path)) <$> importsOf path) sources

spec ∷ Spec
spec = describe "the package and import boundary" $ do
  it "has a library that depends on the foundation, the content package, the Lua host and its runtime, and base libraries, and nothing else" $
    (sort <$> fieldEntries "library" "build-depends:")
      `shouldReturn` ["array", "base", "bytestring", "containers", "hetoimasia-content", "hetoimasia-foundation", "hetoimasia-scripting-lua", "hetoimasia-scripting-lua:runtime-lua", "text"]

  it "exposes the behavior selection, the boot checkpoint, the manifest and the profile, and nothing else" $
    fieldEntries "library" "exposed-modules:"
      `shouldReturn` ["Hetoimasia.LuaEngine.Behavior", "Hetoimasia.LuaEngine.Boot", "Hetoimasia.LuaEngine.Manifest", "Hetoimasia.LuaEngine.Profile"]

  it "imports only pure data libraries, the foundation's time values, the content package's public modules and its own modules: no IO of its own, no concurrency, no environment, no Lua" $ do
    sources ← sourcesUnder "src"
    sources `shouldSatisfy` ((>= 10) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permitted file name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "has a request sublibrary over the profile and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library request" "build-depends:")
      `shouldReturn` ["base", "bytestring", "hetoimasia-lua-engine", "hetoimasia-scripting-lua", "hetoimasia-scripting-lua:runtime-lua", "text"]
    fieldEntries "library request" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Request"]

  it "imports, in the request sublibrary, only the profile, the host's public modules and base libraries: no private module, no content, window, GPU, console, sample or game" $ do
    sources ← sourcesUnder "request"
    sources `shouldSatisfy` ((>= 1) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedRequest name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "has a data sublibrary over the profile, the request adapter, the content package and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library data" "build-depends:")
      `shouldReturn` [ "base"
                     , "bytestring"
                     , "hetoimasia-content"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:request"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "stm"
                     , "text"
                     ]
    fieldEntries "library data" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Data"]

  it "imports, in the data sublibrary, only the profile, the request adapter, the content package's public modules, the host's public modules and base libraries: no private module, window, GPU, console, sample or game" $ do
    sources ← sourcesUnder "data"
    sources `shouldSatisfy` ((>= 1) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedData name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "has a modules sublibrary over the profile, the request adapter, the content package, the foundation and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library modules" "build-depends:")
      `shouldReturn` [ "base"
                     , "bytestring"
                     , "containers"
                     , "hetoimasia-content"
                     , "hetoimasia-foundation"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:request"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "stm"
                     , "text"
                     ]
    fieldEntries "library modules" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Modules"]

  it "imports, in the modules sublibrary, only the profile, the request adapter, the content package's public modules, the foundation's logger and resource scope, the host's public modules and base libraries: no private module, window, GPU, console, sample or game" $ do
    sources ← sourcesUnder "modules"
    sources `shouldSatisfy` ((>= 6) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedModules name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "has a texture sublibrary over the profile, the request adapter, the content package, the bounded PNG decoder, the foundation and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library texture" "build-depends:")
      `shouldReturn` [ "base"
                     , "bytestring"
                     , "containers"
                     , "hetoimasia-asset"
                     , "hetoimasia-asset-image"
                     , "hetoimasia-content"
                     , "hetoimasia-foundation"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:request"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "stm"
                     , "text"
                     ]
    fieldEntries "library texture" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Texture", "Hetoimasia.LuaEngine.Texture.Backend"]

  it "imports, in the texture sublibrary, only the profile, the request adapter, the content package's, the decoder's, the foundation's and the host's public modules and base libraries: no private module, window, GPU, GLFW, Vulkan, console, sample or game" $ do
    sources ← sourcesUnder "texture"
    sources `shouldSatisfy` ((>= 4) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedTexture name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "keeps the texture backend port free of the host: it imports the host's retirement state and the asset package's texel format, and nothing else of the project" $ do
    sources ← sourcesUnder "texture"
    imported ← importedBy sources
    sort (nub [name | (file, name) ← imported, file == "Backend.hs", "Hetoimasia." `isPrefixOf` name])
      `shouldBe` ["Hetoimasia.Asset.Image", "Hetoimasia.Scripting.Lua.Provider"]

  it "has a scene sublibrary over the profile, the texture authority, the pure renderer packages and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library scene" "build-depends:")
      `shouldReturn` [ "base"
                     , "bytestring"
                     , "containers"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:texture"
                     , "hetoimasia-math"
                     , "hetoimasia-render-2d"
                     , "hetoimasia-render-api"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "text"
                     ]
    fieldEntries "library scene" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Scene"]

  it "imports, in the scene sublibrary, only the profile, the texture sublibrary, the renderer's and the math package's public modules, the host's public modules and base libraries: no oracle, private module, window, GPU, GLFW, Vulkan, content, console, sample or game" $ do
    sources ← sourcesUnder "scene"
    sources `shouldSatisfy` ((>= 7) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedScene name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "has a facade sublibrary over the profile, the request adapter, the data provider, the module coordinator, the content package, the foundation and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library facade" "build-depends:")
      `shouldReturn` [ "base"
                     , "bytestring"
                     , "containers"
                     , "hetoimasia-content"
                     , "hetoimasia-foundation"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:data"
                     , "hetoimasia-lua-engine:modules"
                     , "hetoimasia-lua-engine:request"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "stm"
                     , "text"
                     ]
    fieldEntries "library facade" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Facade"]

  it "imports, in the facade sublibrary, only the configuration boundary, the three services it binds, the content package's and the foundation's public modules, the host's public modules and base libraries: no texture, scene, private module, window, GPU, GLFW, Vulkan, console, sample or game" $ do
    sources ← sourcesUnder "facade"
    sources `shouldSatisfy` ((>= 8) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedFacade name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "has a terrain sublibrary over the facade, the request adapter, the terrain packages, the content package's root key, the foundation and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library terrain" "build-depends:")
      `shouldReturn` [ "base"
                     , "containers"
                     , "hetoimasia-content"
                     , "hetoimasia-foundation"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:facade"
                     , "hetoimasia-lua-engine:request"
                     , "hetoimasia-lua-engine:terrain-names"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "hetoimasia-terrain"
                     , "hetoimasia-terrain-runtime"
                     , "stm"
                     , "text"
                     ]
    fieldEntries "library terrain" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Terrain"]

  it "imports, in the terrain sublibrary, only the configuration boundary, the facade and the request adapter, the terrain packages' and the foundation's public modules, the content package's root key, the host's public modules and base libraries: no private module, other content module, window, GPU, GLFW, Vulkan, console, sample or game" $ do
    sources ← sourcesUnder "terrain"
    sources `shouldSatisfy` ((>= 1) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedTerrain name)] `shouldBe` []
    -- the arbitration of an open's name is the one implementation module the adapter imports: from a private sub-library of its own
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name, name /= "Hetoimasia.LuaEngine.Terrain.Internal.Arbitration"] `shouldBe` []

  it "keeps the arbitration of an open's name in a private sub-library that imports base libraries only, and that only the terrain sublibrary and this suite depend on" $ do
    (sort <$> fieldEntries "library terrain-names" "build-depends:") `shouldReturn` ["base", "containers", "stm", "text"]
    fieldEntries "library terrain-names" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Terrain.Internal.Arbitration"]
    root ← above "cabal.project"
    cabal ← readFile (root </> "packages" </> "lua-engine" </> "hetoimasia-lua-engine.cabal")
    ("library terrain-names\n    import: language\n    visibility: private\n" `isInfixOf` cabal) `shouldBe` True
    sources ← sourcesUnder "terrain-names"
    sources `shouldSatisfy` ((>= 1) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, "Hetoimasia." `isPrefixOf` name] `shouldBe` []

  it "keeps the facade and the session free of any terrain package: the terrain operations are abstract there, and only the terrain sublibrary binds the service" $ do
    facade ← sourcesUnder "facade" >>= importedBy
    session ← sourcesUnder "session" >>= importedBy
    [file <> ": " <> name | (file, name) ← facade <> session, "Hetoimasia.Terrain" `isPrefixOf` name] `shouldBe` []
    [file <> ": " <> name | (file, name) ← facade <> session, name == "Hetoimasia.LuaEngine.Terrain"] `shouldBe` []

  it "has a session sublibrary over the configuration boundary, the facade and the services it composes, the content package, the foundation, the runtime's supervision and the host's public modules, and nothing else" $ do
    (sort <$> fieldEntries "library session" "build-depends:")
      `shouldReturn` [ "base"
                     , "bytestring"
                     , "containers"
                     , "hetoimasia-content"
                     , "hetoimasia-foundation"
                     , "hetoimasia-lua-engine"
                     , "hetoimasia-lua-engine:data"
                     , "hetoimasia-lua-engine:facade"
                     , "hetoimasia-lua-engine:modules"
                     , "hetoimasia-lua-engine:request"
                     , "hetoimasia-lua-engine:session-harness"
                     , "hetoimasia-runtime"
                     , "hetoimasia-scripting-lua"
                     , "hetoimasia-scripting-lua:runtime-lua"
                     , "stm"
                     , "text"
                     ]
    fieldEntries "library session" "exposed-modules:"
      `shouldReturn` [ "Hetoimasia.LuaEngine.Session"
                     , "Hetoimasia.LuaEngine.Session.Control"
                     , "Hetoimasia.LuaEngine.Session.Failure"
                     , "Hetoimasia.LuaEngine.Session.Pacing"
                     , "Hetoimasia.LuaEngine.Session.State"
                     ]

  it "keeps the session's test seams in a private sublibrary that no public library exposes, whose only dependencies are base and the configuration boundary" $ do
    -- the stanza says it is private
    stanza ← stanzaBody "library session-harness"
    stanza `shouldSatisfy` any (\line → "visibility:" `isInfixOf` line && "private" `isInfixOf` line)
    fieldEntries "library session-harness" "exposed-modules:" `shouldReturn` ["Hetoimasia.LuaEngine.Session.Harness"]
    (sort <$> fieldEntries "library session-harness" "build-depends:") `shouldReturn` ["base", "hetoimasia-lua-engine"]
    -- no public library lists the harness module, and the harness is a type the session shows abstractly
    mapM_
      ( \header → do
          exposed ← fieldEntries header "exposed-modules:"
          exposed `shouldSatisfy` notElem "Hetoimasia.LuaEngine.Session.Harness"
      )
      ["library session"]
    sources ← sourcesUnder "session-harness"
    imported ← importedBy sources
    sort (nub [name | (_, name) ← imported, "Hetoimasia." `isPrefixOf` name]) `shouldBe` ["Hetoimasia.LuaEngine.Manifest"]

  it "imports, in the session sublibrary, only the configuration boundary, the facade and the services it composes, the content package's, the foundation's and the runtime's public modules, the host's public modules and base libraries: no texture, scene, private module, window, GPU, GLFW, Vulkan, console, sample or game" $ do
    sources ← sourcesUnder "session"
    sources `shouldSatisfy` ((>= 7) . length)
    imported ← importedBy sources
    [file <> ": " <> name | (file, name) ← imported, not (permittedSession name)] `shouldBe` []
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name] `shouldBe` []

  it "keeps the session's state machine, failure schema and pacing pure: they import no concurrency, no IO and no Lua host" $ do
    sources ← sourcesUnder "session"
    imported ← importedBy sources
    let pure' = ["State.hs", "Failure.hs", "Pacing.hs"]
        effectful name = any (`isPrefixOf` name) ["Control.Concurrent", "Control.Exception", "System.", "Hetoimasia.Runtime.", "Hetoimasia.Foundation.Log", "Hetoimasia.Foundation.Resource", "Hetoimasia.Foundation.Worker", "Hetoimasia.Content", "Hetoimasia.LuaEngine.Facade", "Hetoimasia.LuaEngine.Modules", "Hetoimasia.LuaEngine.Data"]
    [file <> ": " <> name | (file, name) ← imported, file `elem` pure', effectful name] `shouldBe` []
    -- the only host module the pure ones read is the instance failure's shape, which the failure schema classifies
    sort (nub [name | (file, name) ← imported, file `elem` pure', "Hetoimasia.Scripting." `isPrefixOf` name])
      `shouldBe` ["Hetoimasia.Scripting.Lua.Instance", "Hetoimasia.Scripting.Lua.Runtime"]

  it "calls the session's logger in one place, the attempt to write one diagnostic, and reaches it by no other path in the session sublibrary" $ do
    sources ← sourcesUnder "session"
    contents ← mapM (\path → (,) (takeFileName path) <$> readFile path) sources
    let mentions word =
          sort
            [ name
            | (name, text) ← contents
            , line ← lines text
            , not ("--" `isPrefixOf` trim line)
            , not ("import " `isPrefixOf` line)
            , word `isInfixOf` line
            ]
    -- the sink is called by name on one line of one module (the attempt, which only the writer and the negative controls make)
    mentions "logInfo" `shouldBe` ["Run.hs"]
    mentions "logError" `shouldBe` ["Run.hs"]
    -- the session's logger is a field and is read where that attempt is made; the specification's is handed on twice: to the
    -- session record, and to the module coordinator, whose diagnostic is written on the owner's own thread
    mentions "sessionLogger" `shouldBe` ["Run.hs", "Types.hs"]
    mentions "sxLogger" `shouldBe` ["Run.hs", "Run.hs", "Types.hs"]

  it "lets only the behavior selection import the Lua host and runtime, and only their public modules" $ do
    sources ← sourcesUnder "src"
    imported ← importedBy sources
    [file | (file, name) ← imported, "Hetoimasia.Scripting." `isPrefixOf` name, file /= "Behavior.hs"] `shouldBe` []
    sort (nub [name | (file, name) ← imported, file == "Behavior.hs", "Hetoimasia.Scripting." `isPrefixOf` name])
      `shouldBe` [ "Hetoimasia.Scripting.Lua.Instance"
                 , "Hetoimasia.Scripting.Lua.Owner"
                 , "Hetoimasia.Scripting.Lua.Scheduled"
                 ]

  it "lets only the boot checkpoint import the content package, and only its public modules" $ do
    sources ← sourcesUnder "src"
    imported ← importedBy sources
    [file | (file, name) ← imported, "Hetoimasia.Content" `isPrefixOf` name, file /= "Boot.hs"] `shouldBe` []
    sort (nub [name | (file, name) ← imported, file == "Boot.hs", "Hetoimasia.Content" `isPrefixOf` name])
      `shouldBe` ["Hetoimasia.Content", "Hetoimasia.Content.Identity", "Hetoimasia.Content.Inventory"]

  it "is used by its own suite only through public modules: the manifest, the profile, the request adapter, the boot checkpoint, the content package's and the host's public interface" $ do
    sources ← sourcesUnder "test"
    sources `shouldSatisfy` ((>= 7) . length)
    imported ← importedBy sources
    [ file <> ": " <> name
      | (file, name) ← imported
      , "Hetoimasia." `isPrefixOf` name
      , not (permittedSuite name)
      ]
      `shouldBe` []
    -- no implementation module of the package is imported, but the arbitration of an open's name, which the suite decides with threads (a
    -- private sub-library of the package, reached by nothing else)
    [file <> ": " <> name | (file, name) ← imported, ".Internal" `isInfixOf` name, name /= "Hetoimasia.LuaEngine.Terrain.Internal.Arbitration"] `shouldBe` []

  it "is listed by the ordinary and CPU projects, held to -Werror, and by the Vulkan project only as the graphics adapter's CPU closure" $ do
    root ← above "cabal.project"
    mapM_
      (\file → readFile (root </> file) >>= \listing → ("packages/lua-engine" `isInfixOf` listing) `shouldBe` True)
      ["cabal.project", "cabal.project.cpu"]
    -- The Vulkan project lists it (LFE-17) because the graphics adapter implements the texture pipeline's port of
    -- it; the adapter is what makes the Vulkan project name it, and the package itself stays free of Vulkan and GLFW.
    vulkan ← readFile (root </> "cabal.project.vulkan")
    ("packages/lua-engine-graphics" `isInfixOf` vulkan) `shouldBe` True
    ("packages/lua-engine\n" `isInfixOf` vulkan) `shouldBe` True
    cabal ← readFile (root </> "packages" </> "lua-engine" </> "hetoimasia-lua-engine.cabal")
    let dependencies = [line | line ← lines cabal, "hetoimasia-" `isInfixOf` line, not ("--" `isPrefixOf` dropWhile (== ' ') line)]
    [line | line ← dependencies, any (`isInfixOf` line) ["glfw", "gpu-vulkan", "render-2d-vulkan", "lua-engine-graphics"]] `shouldBe` []
    common ← readFile (root </> "cabal.project.common")
    ("package hetoimasia-lua-engine\n  ghc-options: -Werror -j" `isInfixOf` common) `shouldBe` True

  it "is registered as the non-optional validation group that runs its suite" $ do
    root ← above "cabal.project"
    catalog ← readFile (root </> "tools" </> "validation" </> "catalog.json")
    ("\"hetoimasia-lua-engine:lua-engine-tests\"" `isInfixOf` catalog) `shouldBe` True
    ("\"id\": \"test.lua-engine\"" `isInfixOf` catalog) `shouldBe` True
  where
    permitted file name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Hetoimasia.LuaEngine." `isPrefixOf` name
        || name == "Hetoimasia.Foundation.Time"
        -- Only the behavior selection is over the Lua host's and runtime's public
        -- modules; the manifest and the profile import nothing of them.
        || (file == "Behavior.hs" && "Hetoimasia.Scripting.Lua." `isPrefixOf` name)
        -- Only the boot checkpoint is over the content package, through its
        -- public modules.
        || (file == "Boot.hs" && name `elem` ["Hetoimasia.Content", "Hetoimasia.Content.Identity", "Hetoimasia.Content.Inventory"])
    permittedRequest name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || name `elem` ["Hetoimasia.LuaEngine.Profile"]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
    permittedData name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || name
          `elem` [ "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Request"
                 , "Hetoimasia.Content.Identity"
                 , "Hetoimasia.Content.Inventory"
                 , "Hetoimasia.Content.ReadPool"
                 ]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
    permittedModules name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || "Hetoimasia.LuaEngine.Modules." `isPrefixOf` name
        || name
          `elem` [ "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Request"
                 , "Hetoimasia.Content.Identity"
                 , "Hetoimasia.Content.Inventory"
                 , "Hetoimasia.Content.ReadPool"
                 , "Hetoimasia.Foundation.Log"
                 , "Hetoimasia.Foundation.Resource"
                 ]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
    permittedTerrain name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || name == "Hetoimasia.LuaEngine.Terrain"
        || name
          `elem` [ "Hetoimasia.LuaEngine.Facade"
                 , -- the published root's key, which a host names the content root of an arena it publishes by
                   "Hetoimasia.Content.Identity"
                 , "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Request"
                 , "Hetoimasia.Foundation.Resource"
                 , "Hetoimasia.Terrain.Cell"
                 , -- a regional read's removed intervals and the knowledge of its cells, through the terrain package's public modules
                   "Hetoimasia.Terrain.Changes"
                 , "Hetoimasia.Terrain.Coordinate"
                 , "Hetoimasia.Terrain.Discovery"
                 , "Hetoimasia.Terrain.Query"
                 , "Hetoimasia.Terrain.Residency"
                 , "Hetoimasia.Terrain.Runtime"
                 , -- the public vocabulary of a conditional replacement's request and receipt
                   "Hetoimasia.Terrain.Runtime.Receipt"
                 , "Hetoimasia.Terrain.Runtime.Settlement"
                 , -- the store's public allowance rules, which an open's and a growth's sizes are checked by (TRA-23)
                   "Hetoimasia.Terrain.Runtime.Store"
                 , "Hetoimasia.LuaEngine.Terrain.Internal.Arbitration"
                 , "Hetoimasia.Terrain.Shape"
                 , "Hetoimasia.Terrain.Source"
                 ]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
    permittedTexture name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || "Hetoimasia.LuaEngine.Texture" `isPrefixOf` name
        || name
          `elem` [ "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Request"
                 , "Hetoimasia.Content.Identity"
                 , "Hetoimasia.Content.Inventory"
                 , "Hetoimasia.Content.ReadPool"
                 , "Hetoimasia.Foundation.Resource"
                 , "Hetoimasia.Foundation.Worker"
                 , "Hetoimasia.Asset"
                 , "Hetoimasia.Asset.Image"
                 , "Hetoimasia.Asset.Image.DataMap"
                 , "Hetoimasia.Asset.Image.PngDecode"
                 , "Hetoimasia.Asset.Image.PngPreflight"
                 , "Hetoimasia.Scripting.Lua.Admission"
                 , "Hetoimasia.Scripting.Lua.Lease"
                 , "Hetoimasia.Scripting.Lua.Provider"
                 , "Hetoimasia.Scripting.Lua.Registration"
                 , "Hetoimasia.Scripting.Lua.Value"
                 ]
    permittedScene name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || "Hetoimasia.LuaEngine.Scene" `isPrefixOf` name
        || name
          `elem` [ "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Texture"
                 , "Hetoimasia.Math.Affine2"
                 , "Hetoimasia.Math.Vector"
                 , "Hetoimasia.Render.Api.Texture"
                 , "Hetoimasia.Scripting.Lua.Lease"
                 , "Hetoimasia.Scripting.Lua.Registration"
                 , "Hetoimasia.Scripting.Lua.Value"
                 ]
        || "Hetoimasia.Render.TwoD." `isPrefixOf` name
    permittedFacade name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || "Hetoimasia.LuaEngine.Facade" `isPrefixOf` name
        || name
          `elem` [ "Numeric.Natural"
                 , "Hetoimasia.LuaEngine.Behavior"
                 , "Hetoimasia.LuaEngine.Boot"
                 , "Hetoimasia.LuaEngine.Data"
                 , "Hetoimasia.LuaEngine.Manifest"
                 , "Hetoimasia.LuaEngine.Modules"
                 , "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Request"
                 , "Hetoimasia.Content.Identity"
                 , "Hetoimasia.Content.Inventory"
                 , "Hetoimasia.Foundation.Resource"
                 , "Hetoimasia.Foundation.Time"
                 ]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
    permittedSession name =
      "Data." `isPrefixOf` name
        || "GHC." `isPrefixOf` name
        || "Control." `isPrefixOf` name
        || "Hetoimasia.LuaEngine.Session" `isPrefixOf` name
        || name
          `elem` [ "Hetoimasia.LuaEngine.Behavior"
                 , "Hetoimasia.LuaEngine.Boot"
                 , "Hetoimasia.LuaEngine.Data"
                 , "Hetoimasia.LuaEngine.Facade"
                 , "Hetoimasia.LuaEngine.Manifest"
                 , "Hetoimasia.LuaEngine.Modules"
                 , "Hetoimasia.LuaEngine.Profile"
                 , "Hetoimasia.LuaEngine.Request"
                 , "Hetoimasia.Content.Identity"
                 , "Hetoimasia.Content.Inventory"
                 , "Hetoimasia.Content.ReadPool"
                 , "Hetoimasia.Foundation.Log"
                 , "Hetoimasia.Foundation.Resource"
                 , "Hetoimasia.Foundation.Time"
                 , "Hetoimasia.Foundation.Worker"
                 , "Hetoimasia.Runtime.Supervision"
                 ]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
    permittedSuite name =
      name
        `elem` [ "Hetoimasia.LuaEngine.Manifest"
               , "Hetoimasia.LuaEngine.Behavior"
               , "Hetoimasia.LuaEngine.Boot"
               , "Hetoimasia.LuaEngine.Profile"
               , "Hetoimasia.LuaEngine.Request"
               , "Hetoimasia.LuaEngine.Data"
               , "Hetoimasia.LuaEngine.Modules"
               , "Hetoimasia.LuaEngine.Facade"
               , "Hetoimasia.LuaEngine.Session"
               , "Hetoimasia.LuaEngine.Session.Control"
               , "Hetoimasia.LuaEngine.Session.Failure"
               , "Hetoimasia.LuaEngine.Session.Harness"
               , "Hetoimasia.LuaEngine.Session.Pacing"
               , "Hetoimasia.LuaEngine.Session.State"
               , "Hetoimasia.LuaEngine.Texture"
               , "Hetoimasia.LuaEngine.Terrain"
               , "Hetoimasia.LuaEngine.Scene"
               , "Hetoimasia.Terrain.Cell"
               , "Hetoimasia.Terrain.Coordinate"
               , -- the regional examples read the native snapshot's cells and knowledge through the terrain package's public modules
                 "Hetoimasia.Terrain.Discovery"
               , -- the host-published examples open an arena over the game's function through the terrain package's public generator
                 -- module
                 "Hetoimasia.Terrain.Generated"
               , -- The public surface formula, which the replacement group resolves a reloaded corner mask through.
                 "Hetoimasia.Terrain.Geometry"
               , "Hetoimasia.Terrain.Query"
               , "Hetoimasia.Terrain.Residency"
               , "Hetoimasia.Terrain.Runtime"
               , "Hetoimasia.Terrain.Runtime.Receipt"
               , "Hetoimasia.Terrain.Runtime.Settlement"
               , "Hetoimasia.Terrain.Shape"
               -- the terrain runtime's public storage inputs: the rig names its volume and sizes its
               -- allowance (#665's explicit storage inputs)
               , "Hetoimasia.Terrain.Runtime.Storage"
               , "Hetoimasia.Terrain.Runtime.Store"
               , -- the terrain runtime's test-only seam library: the storage examples (TRA-23) inject native faults through it
                 "Hetoimasia.Terrain.Runtime.Testing"
               , "Hetoimasia.LuaEngine.Terrain.Internal.Arbitration"
               , "Hetoimasia.Terrain.Source"
               , "Hetoimasia.Asset.Image"
               , "Hetoimasia.Asset.Image.DataMap"
               , "Hetoimasia.Math.Affine2"
               , "Hetoimasia.Math.Vector"
               , "Hetoimasia.Render.Api.Texture"
               , "Hetoimasia.Render.Api.Texture.Backend"
               , "Hetoimasia.Content.ReadPool"
               , "Hetoimasia.Foundation.Time"
               , "Hetoimasia.Foundation.Log"
               , "Hetoimasia.Foundation.Resource"
               , "Hetoimasia.Foundation.Worker"
               , "Hetoimasia.Runtime.Logging"
               , "Hetoimasia.Runtime.Supervision"
               , "Hetoimasia.Content"
               , "Hetoimasia.Content.Identity"
               , "Hetoimasia.Content.Inventory"
               ]
        || "Hetoimasia.Scripting.Lua." `isPrefixOf` name
        || "Hetoimasia.Render.TwoD." `isPrefixOf` name
