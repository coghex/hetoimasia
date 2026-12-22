{-# LANGUAGE OverloadedStrings #-}

-- | The Lua the engine itself runs, before any authored code: the chunk that rebinds @print@ and
-- @warn@ and builds the facade, and the export module the facade's builder is handed through.
--
-- = What it is for, and what it is not
--
-- The bindings of the engine live in a hidden namespace ('engineNamespaceName'). The initial chunk
-- reads them into local names, removes the namespace from the globals, rebinds @print@ and @warn@ to
-- bounded writers, and defines the builder that makes a facade for one instance. The builder is
-- reachable once, through a global that the first call removes ('engineBuilderName'), and the export
-- module that takes it runs at initialization, before the owner loads or runs anything authored: after
-- that nothing a script can name reaches the namespace, the builder or the original @print@ and @warn@.
-- This is trusted-code hygiene and not hostile-code isolation (there is no @debug@ library and no
-- @load@, which is what keeps the locals out of reach).
--
-- A facade's functions are closures over their instance's identity. Each calls the engine's @check@
-- binding with that identity first, which refuses a facade used by another instance or from a module's
-- top level, and then the binding that does the work, with the caller's arguments unchanged so that
-- the host's own arity and type refusals are the call's. The two optional-argument calls pass an
-- omitted optional as an explicit nil, which is how the host counts it.
module Hetoimasia.LuaEngine.Facade.Source
  ( engineChunk
  , engineChunkName
  , builderSource
  , builderIdentity
  ) where

import Data.ByteString (ByteString)
import Data.Text (Text)
import qualified Data.Text as Text
import qualified Data.Text.Encoding as Text
import Hetoimasia.LuaEngine.Facade.Types (engineBuilderName, engineNamespaceName, stateUnavailableMessage)
import Hetoimasia.Scripting.Lua.Output (renderFunctionLinesWith)
import Hetoimasia.Scripting.Lua.Owner (ChunkName, ExportIdentity (ExportIdentity), ExportSource (..), chunkName)

-- | The name the initial chunk is loaded under.
engineChunkName ∷ ChunkName
engineChunkName = chunkName "hetoimasia-engine"

-- | The identity of the builder's export module. It cannot be a module identity: those begin with
-- the length of a root, at most 128, and this begins with a byte past it.
builderIdentity ∷ ExportIdentity
builderIdentity = ExportIdentity "\255hetoimasia-engine/facade"

-- | The export module the builder is taken from: one table, holding the builder under @build@.
builderSource ∷ ExportSource
builderSource =
  ExportSource
    { exportIdentity = builderIdentity
    , exportLabel = "hetoimasia-engine/facade"
    , exportText = Text.encodeUtf8 ("return { build = " <> engineBuilderName <> "() }")
    }

-- | The initial chunk, for a call that writes at most this many bytes, with the graphics layout (the texture
-- request, the window request, the scene publication and the texture release) when a composition injected one, and
-- with the presentation-input layout (@api.input.poll@ and @api.input.acknowledgeReset@) when it also opted in to input.
engineChunk ∷ Bool → Bool → Bool → Int → ByteString
engineChunk graphics input terrain limit = Text.encodeUtf8 (Text.unlines (prelude <> renderFunctionLinesWith limit <> body))
  where
    ns = engineNamespaceName
    prelude =
      [ "local E = " <> ns
      , ns <> " = nil"
      , "local tostring, concat, select, sub = tostring, table.concat, select, string.sub"
      ]
    body ∷ [Text]
    body =
      [ "local out, err = E.out, E.err"
      , "print = function(...) out(render('', ...)) end"
      , "warn = function(...) err(render('', ...)) end"
      , "local bind, check = E.bind, E.check"
      , "local content_module, content_data = E.content_module, E.content_data"
      , "local module_ops = { ready = E.ready_module, take = E.take_module, cancel = E.cancel_module, wait = E.wait_module }"
      , "local data_ops = { ready = E.ready_data, take = E.take_data, cancel = E.cancel_data, wait = E.wait_data }"
      , "local tick, tick_seconds, seconds = E.tick, E.tick_seconds, E.seconds"
      , "local prepare_ticks, wait_ticks = E.prepare_wait_ticks, E.wait_ticks"
      , "local prepare_seconds, wait_seconds = E.prepare_wait_seconds, E.wait_seconds"
      , "local yield = E.yield"
      , "local session_status, session_quit, unavailable = E.session_status, E.session_quit, E.state_unavailable"
      , "local error = error"
      ]
        <> graphicsLocals
        <> inputLocals
        <> terrainLocals
        <> bodyTail
    -- The graphics layout (LFE-21): the same in either role, so that a logical instance's call is an ordinary error of
    -- the binding rather than a missing field. The window and the texture calls take exactly their declared arguments
    -- and pass them unchanged, so the host's arity is the call's.
    textureMember = if graphics then ", texture = starter(content_texture, texture_ops)" else ""
    graphicsMembers ∷ [Text]
    graphicsMembers
      | graphics =
          [ "    window = { open = starter1(window_open, window_ops) },"
          , "    scene = { publish = guard(scene_publish) },"
          , "    texture = { release = guard(texture_release) },"
          ]
      | otherwise = []
    graphicsLocals ∷ [Text]
    graphicsLocals
      | graphics =
          [ "local content_texture, window_open, scene_publish, texture_release = E.content_texture, E.window_open, E.scene_publish, E.texture_release"
          , "local texture_ops = { ready = E.ready_texture, take = E.take_texture, cancel = E.cancel_texture, wait = E.wait_texture }"
          , "local window_ops = { ready = E.ready_window, take = E.take_window, cancel = E.cancel_window, wait = E.wait_window }"
          ]
      | otherwise = []
    -- The input layout (TRA-6): present only when the composition injected input, and then the same in either role, so
    -- that a logical instance's call is an ordinary error of the binding rather than a missing field. Both calls take
    -- exactly their declared arguments and pass them unchanged, so the host's arity is the call's.
    inputLocals ∷ [Text]
    inputLocals
      | input = ["local input_poll, input_acknowledge_reset = E.input_poll, E.input_acknowledge_reset"]
      | otherwise = []
    inputMembers ∷ [Text]
    inputMembers
      | input = ["    input = { poll = guard(input_poll), acknowledgeReset = guard(input_acknowledge_reset) },"]
      | otherwise = []
    -- The terrain layout (TRA-5, TRA-23): present only when the composition injected terrain, and then the same in either role.
    -- Every call but the optional options of @open@ and the optional pick of @remove@, @narrow@ and @replace@ takes exactly its declared
    -- arguments and passes them unchanged, so the host's arity is the call's; @open@, @remove@, @narrow@ and @replace@ pass an omitted last
    -- argument as an explicit nil, which is how the host counts it.
    terrainLocals ∷ [Text]
    terrainLocals
      | terrain =
          [ "local terrain_open, terrain_attach, terrain_cell, terrain_column = E.terrain_open, E.terrain_attach, E.terrain_cell, E.terrain_column"
          , "local terrain_attach_host = E.terrain_attach_host"
          , "local terrain_surface, terrain_remove, terrain_release = E.terrain_surface, E.terrain_remove, E.terrain_release"
          , "local terrain_narrow = E.terrain_narrow"
          , "local terrain_replace, terrain_incarnation, terrain_acknowledge = E.terrain_replace, E.terrain_incarnation, E.terrain_acknowledge"
          , "local terrain_replace_ops = { ready = E.ready_terrain_replace, take = E.take_terrain_replace, cancel = E.cancel_terrain_replace, wait = E.wait_terrain_replace }"
          , "local terrain_incarnation_ops = { ready = E.ready_terrain_incarnation, take = E.take_terrain_incarnation, cancel = E.cancel_terrain_incarnation, wait = E.wait_terrain_incarnation }"
          , "local terrain_arena_ops = { ready = E.ready_terrain_arena, take = E.take_terrain_arena, cancel = E.cancel_terrain_arena, wait = E.wait_terrain_arena }"
          , "local terrain_cell_ops = { ready = E.ready_terrain_cell, take = E.take_terrain_cell, cancel = E.cancel_terrain_cell, wait = E.wait_terrain_cell }"
          , "local terrain_column_ops = { ready = E.ready_terrain_column, take = E.take_terrain_column, cancel = E.cancel_terrain_column, wait = E.wait_terrain_column }"
          , "local terrain_surface_ops = { ready = E.ready_terrain_surface, take = E.take_terrain_surface, cancel = E.cancel_terrain_surface, wait = E.wait_terrain_surface }"
          , "local terrain_remove_ops = { ready = E.ready_terrain_remove, take = E.take_terrain_remove, cancel = E.cancel_terrain_remove, wait = E.wait_terrain_remove }"
          , "local terrain_narrow_ops = { ready = E.ready_terrain_narrow, take = E.take_terrain_narrow, cancel = E.cancel_terrain_narrow, wait = E.wait_terrain_narrow }"
          , "local terrain_status, terrain_grow_storage, terrain_retry_storage = E.terrain_status, E.terrain_grow_storage, E.terrain_retry_storage"
          , "local terrain_status_ops = { ready = E.ready_terrain_status, take = E.take_terrain_status, cancel = E.cancel_terrain_status, wait = E.wait_terrain_status }"
          , "local terrain_grow_ops = { ready = E.ready_terrain_grow, take = E.take_terrain_grow, cancel = E.cancel_terrain_grow, wait = E.wait_terrain_grow }"
          , "local terrain_retry_ops = { ready = E.ready_terrain_retry, take = E.take_terrain_retry, cancel = E.cancel_terrain_retry, wait = E.wait_terrain_retry }"
          , "local terrain_region, terrain_decode_corners = E.terrain_region, E.terrain_decode_corners"
          , "local terrain_region_ops = { ready = E.ready_terrain_region, take = E.take_terrain_region, cancel = E.cancel_terrain_region, wait = E.wait_terrain_region }"
          ]
      | otherwise = []
    terrainMembers ∷ [Text]
    terrainMembers
      | terrain =
          [ "    terrain = {"
          , "      open = function(...)"
          , "        check(id)"
          , "        local request, refusal"
          , "        if select('#', ...) == 2 then request, refusal = terrain_open((...), (select(2, ...)), nil) else request, refusal = terrain_open(...) end"
          , "        if request ~= nil then kinds[request] = terrain_arena_ops end"
          , "        return request, refusal"
          , "      end,"
          , "      attach = starter1(terrain_attach, terrain_arena_ops),"
          , "      attach_host = starter1(terrain_attach_host, terrain_arena_ops),"
          , "      cell = starter1(terrain_cell, terrain_cell_ops),"
          , "      column = starter1(terrain_column, terrain_column_ops),"
          , "      surface = starter1(terrain_surface, terrain_surface_ops),"
          , "      remove = function(...)"
          , "        check(id)"
          , "        local request, refusal"
          , "        if select('#', ...) == 2 then request, refusal = terrain_remove((...), (select(2, ...)), nil) else request, refusal = terrain_remove(...) end"
          , "        if request ~= nil then kinds[request] = terrain_remove_ops end"
          , "        return request, refusal"
          , "      end,"
          , "      narrow = function(...)"
          , "        check(id)"
          , "        local request, refusal"
          , "        if select('#', ...) == 4 then request, refusal = terrain_narrow((...), (select(2, ...)), (select(3, ...)), (select(4, ...)), nil) else request, refusal = terrain_narrow(...) end"
          , "        if request ~= nil then kinds[request] = terrain_narrow_ops end"
          , "        return request, refusal"
          , "      end,"
          , "      replace = function(...)"
          , "        check(id)"
          , "        local request, refusal"
          , "        if select('#', ...) == 2 then request, refusal = terrain_replace((...), (select(2, ...)), nil) else request, refusal = terrain_replace(...) end"
          , "        if request ~= nil then kinds[request] = terrain_replace_ops end"
          , "        return request, refusal"
          , "      end,"
          , "      incarnation = starter1(terrain_incarnation, terrain_incarnation_ops),"
          , "      acknowledge = guard(terrain_acknowledge),"
          , "      status = starter1(terrain_status, terrain_status_ops),"
          , "      grow_storage = starter1(terrain_grow_storage, terrain_grow_ops),"
          , "      retry_storage = starter1(terrain_retry_storage, terrain_retry_ops),"
          , "      region = starter1(terrain_region, terrain_region_ops),"
          , "      decode_corners = guard(terrain_decode_corners),"
          , "      release = guard(terrain_release),"
          , "    },"
          ]
      | otherwise = []
    bodyTail ∷ [Text]
    bodyTail =
      [ -- The unavailable-state guard (LFE-26). It names no parameter and reads no argument: whatever a script
        -- passes is dropped unread, and nothing it passes can run. The engine binding latches the whole
        -- session's failure and stop first (and writes the one diagnostic); only then is the error raised, with
        -- the fixed text and no position. It is a global before any authored module is evaluated, and the
        -- same closure is every facade's @state@, so a captured facade grants it nothing it did not have.
        "local function terminal(...)"
      , "  unavailable()"
      , "  error(\"" <> stateUnavailableMessage <> "\", 0)"
      , "end"
      , "state = terminal"
      , "local function build(ctx)"
      , "  local id = ctx.instance_id"
      , "  bind(id)"
      , "  local function guard(f)"
      , "    return function(...)"
      , "      check(id)"
      , "      return f(...)"
      , "    end"
      , "  end"
      , "  local kinds = setmetatable({}, { __mode = 'k' })"
      , "  local function starter(f, ops)"
      , "    return function(...)"
      , "      check(id)"
      , "      local request, refusal"
      , "      if select('#', ...) == 1 then request, refusal = f((...), nil) else request, refusal = f(...) end"
      , "      if request ~= nil then kinds[request] = ops end"
      , "      return request, refusal"
      , "    end"
      , "  end"
      , "  local function starter1(f, ops)"
      , "    return function(...)"
      , "      check(id)"
      , "      local request, refusal = f(...)"
      , "      if request ~= nil then kinds[request] = ops end"
      , "      return request, refusal"
      , "    end"
      , "  end"
      , "  local function operation(name)"
      , "    return function(...)"
      , "      check(id)"
      , "      return (kinds[(...)] or data_ops)[name](...)"
      , "    end"
      , "  end"
      , "  return {"
      , "    role = ctx.role,"
      , "    content_id = ctx.content_id,"
      , "    instance_id = id,"
      , "    content = { module = starter(content_module, module_ops), data = starter(content_data, data_ops)" <> textureMember <> " },"
      , "    request = {"
      , "      ready = operation('ready'),"
      , "      take = operation('take'),"
      , "      cancel = operation('cancel'),"
      , "      wait = operation('wait'),"
      , "    },"
      , "    session = { status = guard(session_status), quit = guard(session_quit) },"
      ]
        <> graphicsMembers
        <> inputMembers
        <> terrainMembers
        <> [ "    state = terminal,"
      , "    time = {"
      , "      tick = guard(tick),"
      , "      tick_seconds = guard(tick_seconds),"
      , "      seconds = guard(seconds),"
      , "      wait_ticks = function(...)"
      , "        check(id)"
      , "        return wait_ticks(prepare_ticks(...))"
      , "      end,"
      , "      wait_seconds = function(...)"
      , "        check(id)"
      , "        local high, low = prepare_seconds(...)"
      , "        return wait_seconds(high, low)"
      , "      end,"
      , "      yield = guard(yield),"
      , "    },"
      , "  }"
      , "end"
      , "local pending = build"
      , engineBuilderName <> " = function()"
      , "  local taken = pending"
      , "  pending = nil"
      , "  " <> engineBuilderName <> " = nil"
      , "  return taken"
      , "end"
      ]
