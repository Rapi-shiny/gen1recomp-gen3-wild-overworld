return function(mod)
  mod.options:define({
    { key = "test_shiny_stars", label = "TEST SHINY STARS", type = "toggle", default = false },
  })
  local Native = require("src.mods.Runtime")
  local Encounters = require("src.core.game3.encounters")
  local Collision = require("src.core.game3.collision")
  local Effects = require("src.core.game3.field_effects")
  local Forced = require("src.core.game3.forced_movement")
  local Objects = require("src.core.game3.objects")
  local Player = require("src.core.game3.player")
  local Field = require("src.core.game3.field")
  local Runtime = require("src.core.game3.runtime")
  local Battle = require("src.core.game3.battle")
  local Safari = require("src.core.game3.safari")
  local Pokemon = require("src.core.game3.pokemon")
  local Pipelines = require("src.render.Pipelines")
  local FieldView = require("src.core.game3.field_view")
  local PmdSprite = require("src.import.pmd.Sprite")
  local state = { owner = Native.events, actors = {}, clock = 0, elapsed = 0, art = {} }
  local directions = {
    { 1, 0, "right" }, { -1, 0, "left" }, { 0, 1, "down" }, { 0, -1, "up" },
  }
  Encounters._hoennWildOverworld = state

  local function voxelCards()
    local sv = mod.find and mod.find("supervoxel69")
    local cards = sv and sv.exports and sv.exports.actors
    if cards and type(cards.capturing) == "function" and type(cards.card) == "function" then
      return cards, sv.exports.lib
    end
  end

  local function installVoxelGhostFilter(lib)
    if not (lib and lib.gen3) then return end
    local ok, actors = pcall(lib.gen3, "Actors")
    if not (ok and actors and actors.drawGhost and actors.records) then return end
    if actors._hoennWildCards then return actors._hoennWildCards end
    local images = setmetatable({}, { __mode = "k" })
    actors._hoennWildCards = images
    local drawGhost = actors.drawGhost
    function actors.drawGhost(...)
      local records, count = actors.records()
      local removed = {}
      for i = 1, count do
        local row = records[i]
        if row.card and images[row.card.image] and row.sx and row.sz
            and not Collision.isGrass(math.floor(row.sx / 16), math.floor(row.sz / 16)) then
          removed[#removed + 1] = { row = row, card = row.card }
          row.card = nil
        end
      end
      local drawn, result = pcall(drawGhost, ...)
      for _, entry in ipairs(removed) do entry.row.card = entry.card end
      if not drawn then error(result, 0) end
      return result
    end
    return images
  end

  local function unsupportedVoxel()
    return Pipelines.worldPipeline() == "supervoxel69" and not voxelCards()
  end

  local function artFor(species)
    if state.art[species] ~= nil then return state.art[species] end
    local name = Pokemon.keyName(species)
    local ok, art = pcall(function()
      if not name then return end
      local key = name:lower()
      local entry = mod.packs:entry("pmd_red", "sprites", key)
      if not entry and mod.packs.entries then
        local national = Pokemon.national(species)
        for id, candidate in pairs(mod.packs:entries("pmd_red", "sprites") or {}) do
          if type(candidate) == "table" and candidate.sprite
              and candidate.sprite.dexNumber == national then
            key = candidate.id or (type(id) == "string" and id)
            if key then entry = candidate; break end
          end
        end
      end
      if not entry then return end
      local metadata = mod.packs:metadata("pmd_red", "sprites", key)
      if not (entry and entry.sprite and metadata) then return end
      local path = PmdSprite.definition(entry).image
      local pixels = love.image.newImageData(path)
      local image = love.graphics.newImage(pixels)
      image:setFilter("nearest", "nearest")
      return { renderer = PmdSprite.new(entry, metadata), image = image,
        width = entry.sprite.frameWidth, height = entry.sprite.frameHeight,
        pixels = pixels, quads = {}, feet = {} }
    end)
    state.art[species] = ok and art or false
    return state.art[species]
  end

  local function reset()
    state.actors, state.map, state.pending = {}, nil, nil
  end
  mod.events:on("map.entered", reset)
  mod.events:on("map.reloaded", reset)
  mod.events:on("save.loaded", reset)

  local function hasActor(x, y)
    for i, actor in ipairs(state.actors) do
      if (actor.x == x and actor.y == y)
          or (actor.motion and actor.motion.x == x and actor.motion.y == y) then return i end
    end
  end

  local function habitatAt(x, y)
    if Collision.isWater(x, y) then return "water" end
    return Encounters.terrainAt(x, y)
  end

  local function reachable(game, x, y, terrain, radius)
    local queue = { { x, y, 0 } }
    local seen = { [x .. "," .. y] = true }
    local candidates = {}
    for _, cell in ipairs(queue) do
      local cx, cy, distance = cell[1], cell[2], cell[3]
      if distance >= 1 and habitatAt(cx, cy) == terrain and not hasActor(cx, cy) then
        candidates[#candidates + 1] = cell
      end
      if distance < (radius or 5) then
        for _, d in ipairs(directions) do
          local nx, ny = cx + d[1], cy + d[2]
          local key = nx .. "," .. ny
          if not seen[key] and Collision.inBounds(nx, ny) and not Collision.warpAt(nx, ny)
              and (Collision.isWater(nx, ny) == true) == (terrain == "water") then
            local behavior = Collision.behavior(nx, ny)
            if behavior and not Collision.isWarpMetatileBehavior(behavior)
                and not Forced.isForcedMovementTile(behavior)
                and Collision.canEnter(game, nx, ny, { fromX = cx, fromY = cy, dir = d[3],
                  surfing = terrain == "water", elevation = Player.currentElevation }) then
              seen[key] = true
              queue[#queue + 1] = { nx, ny, distance + 1 }
            end
          end
        end
      end
    end
    return candidates
  end

  local function addActor(encounter, art, cell)
    local session = Runtime.getSession()
    local trainerId = session and (session.trainerId or session.id or session.playerId)
    local shiny = trainerId and encounter.personality ~= nil and Pokemon.isShiny({
      species = encounter.species, level = encounter.level, personality = encounter.personality,
      otId = trainerId, otSecretId = Pokemon.playerSecretId(session), ivs = encounter.ivs,
    })
    state.actors[#state.actors + 1] = { x = cell[1], y = cell[2], art = art,
      encounter = encounter, shiny = shiny, expires = state.elapsed + 30,
      moveAt = state.elapsed + 1.5 + math.random(),
      terrain = habitatAt(cell[1], cell[2]),
      grassOrigin = Collision.isGrass(cell[1], cell[2]) and { x = cell[1], y = cell[2] } or nil }
  end

  local function stars(g, x, y, scale, pixelAligned)
    local time = state.elapsed * 1.6
    for i = 0, 2 do
      local phase = (time + i / 3) % 1
      local angle = i * 2 * math.pi / 3
      local sx = x + math.floor(8 * math.cos(angle) + 0.5) * scale
      local sy = y + math.floor(6 * math.sin(angle) + 0.5) * scale
      local alpha = math.sin(phase * math.pi)
      local arm = alpha > 0.65 and 5 or 3
      if pixelAligned then
        sx, sy = math.floor(sx + 0.5), math.floor(sy + 0.5)
        alpha = 0.7 + 0.3 * alpha
      end
      local half = (arm - 1) / 2
      g.setColor(1, 0.75, 0.18, alpha)
      g.rectangle("fill", sx - half * scale, sy, arm * scale, scale)
      g.rectangle("fill", sx, sy - half * scale, scale, arm * scale)
      g.setColor(1, 1, 0.83, alpha)
      g.rectangle("fill", sx, sy, scale, scale)
    end
    g.setColor(1, 1, 1, 1)
  end

  local function updateActors(game, dt)
    state.elapsed = state.elapsed + dt
    for i = #state.actors, 1, -1 do
      local actor = state.actors[i]
      if state.elapsed >= actor.expires then
        table.remove(state.actors, i)
      elseif actor.motion then
        if state.elapsed >= actor.motion.started + 0.32 then
          actor.x, actor.y = actor.motion.x, actor.motion.y
          actor.motion = nil
          if actor.grassOrigin and Collision.isGrass(actor.x, actor.y) then
            actor.grassOrigin.x, actor.grassOrigin.y = actor.x, actor.y
          end
        end
      elseif state.elapsed >= actor.moveAt then
        actor.moveAt = state.elapsed + 1.5 + math.random() * 1.5
        local choices = {}
        for _, dir in ipairs(directions) do
          local x, y = actor.x + dir[1], actor.y + dir[2]
          if (x ~= Player.cellX or y ~= Player.cellY)
              and (not Player.moving or x ~= Player.targetX or y ~= Player.targetY)
              and not hasActor(x, y) and Collision.inBounds(x, y)
              and not Collision.warpAt(x, y) then
            local habitat = habitatAt(x, y)
            local origin = actor.grassOrigin
            local staysInHabitat = habitat == actor.terrain
            if origin then
              staysInHabitat = Collision.isGrass(x, y) or (habitat == nil
                and math.abs(x - origin.x) + math.abs(y - origin.y) <= 3)
            end
            local behavior = Collision.behavior(x, y)
            if staysInHabitat and behavior and not Collision.isWarpMetatileBehavior(behavior)
                and not Forced.isForcedMovementTile(behavior)
                and Collision.canEnter(game, x, y, { fromX = actor.x, fromY = actor.y, dir = dir[3],
                  surfing = actor.terrain == "water", elevation = Collision.elevationAt(actor.x, actor.y) }) then
              choices[#choices + 1] = { x = x, y = y, facing = dir[3] }
            end
          end
        end
        if #choices > 0 then
          local cell = choices[math.random(#choices)]
          actor.facing = cell.facing
          actor.motion = { x = cell.x, y = cell.y, started = state.elapsed }
        end
      end
    end
  end

  local nativeStep = Encounters.onStep
  local spawnTimer = 0
  mod.hooks:wrap("input.step", function(next, game, dt)
    local result = next(game, dt)
    local session = Runtime.getSession()
    if not (game and game.phase == "field" and session and Runtime.isActive())
        or Safari.isActive(session)
        or Runtime.uiBusy() or Field.isLocked() or Battle.isActive() or unsupportedVoxel() then
      spawnTimer = 0
      return result
    end
    if state.map ~= session.map then reset(); state.map = session.map end
    updateActors(game, dt or 1 / 60)
    if Player.underwater or not Player.isVisible() then return result end
    spawnTimer = spawnTimer + (dt or 1 / 60)
    if spawnTimer < 0.6 then return result end
    spawnTimer = 0
    local terrain = Player.surfing and "water" or "land"
    if #state.actors >= 4 then
      return result
    end
    local candidates = reachable(game, Player.cellX, Player.cellY, terrain, 10)
    for _ = 1, math.min(2, #candidates) do
      if #state.actors >= 4 then break end
      local cell = table.remove(candidates, math.random(#candidates))
      local encounter = nativeStep(session.map, terrain, { x = cell[1], y = cell[2] })
      local art = encounter and artFor(encounter.species)
      if art then addActor(encounter, art, cell) end
    end
    return result
  end)

  function state.step(next, map, terrain, opts)
    if Safari.isActive(Runtime.getSession()) then
      state.actors, state.pending = {}, nil
      return next(map, terrain, opts)
    end
    if state.map ~= map then reset(); state.map = map end
    local x, y = opts and opts.x, opts and opts.y
    if not (x and y) or unsupportedVoxel() then
      state.actors = {}
      return next(map, terrain, opts)
    end
    state.clock = state.clock + 1
    terrain = terrain or habitatAt(x, y)
    for i = #state.actors, 1, -1 do
      local a = state.actors[i]
      if math.abs(x - a.x) + math.abs(y - a.y) > 10 then
        table.remove(state.actors, i)
      end
    end
    local hit = hasActor(x, y)
    if hit then return table.remove(state.actors, hit).encounter end
    local encounter = next(map, terrain, opts)
    if (terrain ~= "land" and terrain ~= "water") or Player.underwater then
      return encounter
    end
    if #state.actors >= 4 then return end
    if state.pending and state.clock >= state.pending.expires then state.pending = nil end
    local art = encounter and artFor(encounter.species)
    if art then
      state.pending = { encounter = encounter, art = art, terrain = terrain, expires = state.clock + 12 }
    end
    local pending = state.pending
    if not pending or pending.terrain ~= terrain then return end
    local runtime = require("src.core.game3.runtime")
    local candidates = reachable(runtime._game, x, y, terrain)
    if #candidates > 0 then
      local cell = candidates[math.random(#candidates)]
      state.pending = nil
      addActor(pending.encounter, pending.art, cell)
    end
  end

  local function drawActors(position, cards, voxelImages)
    if #state.actors == 0 then return end
    local testStars = mod.options:get("test_shiny_stars")
    local g = love.graphics
    g.push("all")
    g.setColor(1, 1, 1, 1)
    for _, a in ipairs(state.actors) do
      local tileX, tileY = a.x, a.y
      if a.motion then
        local progress = math.min(1, (state.elapsed - a.motion.started) / 0.32)
        tileX = tileX + (a.motion.x - tileX) * progress
        tileY = tileY + (a.motion.y - tileY) * progress
      end
      local x, y, scale = position(tileX * 16 + 8, tileY * 16 + 14)
      if x and y and not (Objects.blocks and Objects.blocks(a.x, a.y, nil, Player.currentElevation)) then
        local art = a.art
        local dx, dy = Player.px - a.x * 16, Player.py - a.y * 16
        local facing = a.facing or (math.abs(dx) > math.abs(dy) and (dx > 0 and "right" or "left")
          or (dy < 0 and "up" or "down"))
        art.renderer.pmdTicks = a.motion and math.floor((state.elapsed - a.motion.started) * 60) or 0
        local pose = art.renderer:getPoseGeometry(facing)
        local key = pose.y * art.image:getWidth() + pose.x
        if not art.quads[key] then
          art.quads[key] = g.newQuad(pose.x, pose.y, art.width, art.height,
            art.image:getWidth(), art.image:getHeight())
        end
        local spriteScale = scale * 0.55
        if cards then
          local image, quad = art.image, art.quads[key]
          local ox, oy = pose.anchorX, pose.anchorY
          -- PMD anchors can sit above opaque feet. In 3D that portion
          -- crosses the ground plane and gets clipped by depth testing.
          local feet = art.feet[key]
          if not feet then
            feet = 0
            for py = art.height - 1, 0, -1 do
              for px = 0, art.width - 1 do
                local _, _, _, alpha = art.pixels:getPixel(pose.x + px, pose.y + py)
                if alpha > 0 then feet = py + 1; break end
              end
              if feet > 0 then break end
            end
            art.feet[key] = feet
          end
          oy = math.max(oy, feet + 1)
          if a.shiny or testStars then
            a.sparkleCanvas = a.sparkleCanvas or g.newCanvas(art.width + 24, art.height + 16)
            g.push("all")
            g.setCanvas(a.sparkleCanvas)
            g.origin()
            g.setShader()
            g.setScissor()
            g.clear(0, 0, 0, 0)
            g.setBlendMode("alpha")
            g.draw(image, quad, 12, 16)
            stars(g, ox + 12, oy + 16 - 10, 1)
            g.pop()
            image, quad, ox, oy = a.sparkleCanvas, nil, ox + 12, oy + 16
          end
          if voxelImages then voxelImages[image] = true end
          cards.card({ x = x, y = y, image = image, quad = quad,
            scale = spriteScale, ox = ox, oy = oy,
            elevation = Collision.elevationAt(a.x, a.y), shadow = false })
        else
          g.draw(art.image, art.quads[key], x, y, 0, spriteScale, spriteScale, pose.anchorX, pose.anchorY)
          if a.shiny or testStars then
            stars(g, x, y - 10 * spriteScale, 1, true)
          end
        end
      end
    end
    g.pop()
  end

  function state.draw(camX, camY)
    local pipeline = Pipelines.worldPipeline()
    if pipeline == "supervoxel69" or pipeline == "papermon:hd" then return end
    drawActors(function(x, y) return x - camX, y - camY, 1 end)
  end

  local function papermonImage(art)
    if art.paperImage ~= nil then return art.paperImage or art.image end
    local ok, image = pcall(function()
      local pixels = art.pixels:clone()
      pixels:mapPixel(function(_, _, r, g, b, alpha)
        local gray = 0.2126*r + 0.7152*g + 0.0722*b
        local lift = 0.08 * (1 - math.min(1, gray / 0.4))
        local function soften(channel)
          return math.min(1, channel*0.84 + gray*0.16 + lift)
        end
        return soften(r), soften(g), soften(b), alpha
      end)
      local result = love.graphics.newImage(pixels)
      result:setFilter("nearest", "nearest")
      return result
    end)
    art.paperImage = ok and image or false
    return art.paperImage or art.image
  end

  -- Papermon collects field actors into its depth-tested world. Its custom
  -- renderer draws into an atlas at 1:1, then scales the world quad via drawSize.
  function state.collectPapermon(actors)
    if not actors then return end
    for i, a in ipairs(state.actors) do
      local x, y = a.x * 16, a.y * 16
      if a.motion then
        local t = math.max(0, math.min(1, (state.elapsed - a.motion.started) / 0.32))
        x = x + (a.motion.x - a.x) * 16 * t
        y = y + (a.motion.y - a.y) * 16 * t
      end
      local art = a.art
      local facing = a.facing or "down"
      local renderer = {}
      function renderer:drawSize()
        return art.width + 24, art.height + 16, 0.55
      end
      function renderer:draw(px, py, camX, camY)
        art.renderer.pmdTicks = a.motion and math.floor((state.elapsed - a.motion.started) * 60) or 0
        local pose = art.renderer:getPoseGeometry(facing)
        local key = pose.y * art.image:getWidth() + pose.x
        if not art.quads[key] then
          art.quads[key] = love.graphics.newQuad(pose.x, pose.y, art.width, art.height,
            art.image:getWidth(), art.image:getHeight())
        end
        local feet = art.feet[key]
        if not feet then
          feet = 0
          for row = art.height - 1, 0, -1 do
            for col = 0, art.width - 1 do
              local _, _, _, alpha = art.pixels:getPixel(pose.x + col, pose.y + row)
              if alpha > 0 then feet = row + 1; break end
            end
            if feet > 0 then break end
          end
          art.feet[key] = feet
        end
        local g = love.graphics
        local cx, cy = px - camX + 8, py - camY + 16
        local oy = math.max(pose.anchorY, feet + 1)
        g.setColor(1, 1, 1, 1)
        g.draw(papermonImage(art), art.quads[key], cx, cy, 0, 1, 1, pose.anchorX, oy)
        if a.shiny or mod.options:get("test_shiny_stars") then stars(g, cx, cy - 10, 1, true) end
      end
      actors[#actors + 1] = {
        kind = "gen3_wild_overworld", x = x, y = y, sortY = y + 0.5,
        elevation = Collision.elevationAt(a.x, a.y), i = 95000 + i,
        facing = facing, renderer = renderer,
      }
    end
  end

  function state.drawVoxel()
    local cards, lib = voxelCards()
    if cards and cards.capturing() then
      -- ActorCards subtracts 8 px from Y; the 2D foot position is tile Y + 14.
      drawActors(function(x, y) return x, y + 2, 1 end, cards, installVoxelGhostFilter(lib))
    end
  end

  if not Encounters._hoennWildOverworldInstalled then
    Encounters._hoennWildOverworldInstalled = true
    local onStep = Encounters.onStep
    function Encounters.onStep(map, terrain, opts)
      local active = Encounters._hoennWildOverworld
      if active and active.owner == Native.events then return active.step(onStep, map, terrain, opts) end
      return onStep(map, terrain, opts)
    end
    local drawField = FieldView.draw
    function FieldView.draw(game, width, height, opts, ...)
      local result = drawField(game, width, height, opts, ...)
      local active = Encounters._hoennWildOverworld
      if opts and opts.actorsOnly and active and active.owner == Native.events then active.drawVoxel() end
      return result
    end
    local drawFront = Effects.drawFront
    function Effects.drawFront(camX, camY, ...)
      drawFront(camX, camY, ...)
      local active = Encounters._hoennWildOverworld
      if active and active.owner == Native.events then active.draw(camX or 0, camY or 0) end
    end
    local collectActors = Effects.collectActors
    function Effects.collectActors(actors, camX, camY, ...)
      local result = collectActors(actors, camX, camY, ...)
      local active = Encounters._hoennWildOverworld
      if actors and active and active.owner == Native.events
          and Pipelines.worldPipeline() == "papermon:hd" then
        active.collectPapermon(actors)
      end
      return result
    end
  end
end
