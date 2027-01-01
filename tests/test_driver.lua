-- The real driver.lua against a small fake C4: what only shows up when the
-- Control4 layer and the protocol run together. Runs last — it sets the globals
-- a controller would (C4, Properties, Agent, the On… callbacks).
local json = require("json")

local home = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"

local function controller()
  local c = {
    sent = {}, lines = {}, listening = {}, timers = {}, persisted = {},
    fanReady = true,
    scenes = { { 0, "All Lights" } }, macros = { { 7, "Goodnight" } },
    agentsAnswer = true, itemReads = 0,
  }
  Agent = nil
  Properties = { Port = "8751", ["Automatic Update Check"] = "Off", ["Debug Mode"] = "Off", ["Site Name"] = "" }
  C4SystemEvents = { OnItemAdded = 1 }
  local function list(outer, inner, idTag, records)
    if not c.agentsAnswer then return nil end
    local parts = {}
    for _, r in ipairs(records) do
      parts[#parts + 1] = string.format("<%s><%s>%d</%s><name>%s</name></%s>", inner, idTag, r[1], idTag, r[2], inner)
    end
    return "<" .. outer .. ">" .. table.concat(parts) .. "</" .. outer .. ">"
  end
  C4 = {
    UpdateProperty = function(_, name, value) Properties[name] = value end,
    PersistGetValue = function(_, k) return c.persisted[k] end,
    PersistSetValue = function(_, k, v) c.persisted[k] = v end,
    SetTimer = function(_, ms, fn, repeating)
      local t = { ms = ms, fn = fn, repeating = repeating }
      function t:Cancel() t.cancelled = true end
      c.timers[#c.timers + 1] = t
      return t
    end,
    CreateServer = function() return true end,
    DestroyServer = function() end,
    ServerSend = function(_, _, line) c.lines[#c.lines + 1] = json.decode(line:sub(1, -2)) end,
    ServerCloseClient = function() end,
    GetDevices = function(_, filter)
      local files = filter.C4iNames or ""
      if files:find("light_v2", 1, true) then return { [345] = { deviceName = "Cans", roomId = 12, roomName = "Kitchen" } } end
      if files:find("fan", 1, true) then return { [402] = { deviceName = "Fan", roomId = 12, roomName = "Kitchen" } } end
      return {}
    end,
    GetDeviceVariables = function(_, id)
      if id == 402 and c.fanReady then return { [1000] = { name = "IS_ON" }, [1001] = { name = "CURRENT_SPEED" } } end
      return {}
    end,
    GetDeviceVariable = function() return nil end,
    GetDevicesByC4iName = function(_, file)
      if file == "control4_agent_adv_lighting.c4i" then return { [100] = "Advanced Lighting" } end
      if file == "control4_agent_macros.c4i" then return { [101] = "Macros" } end
      return {}
    end,
    GetProjectItems = function() c.itemReads = c.itemReads + 1; return "" end,
    SendUIRequest = function(_, id, request)
      if id == 402 and request == "GET_SETUP" and c.fanReady then
        return "<fan_setup><speeds_count>4</speeds_count><speed_names>Low,Medium,Medium High,High</speed_names></fan_setup>"
      end
      if id == 100 and request == "GET_SCENE_LIST" then return list("scene_list", "scene_info", "scene_id", c.scenes) end
      if id == 101 and request == "GET_MACROS" then return list("macros", "macro", "id", c.macros) end
    end,
    RegisterVariableListener = function(_, id, var) c.listening[id .. ":" .. var] = (c.listening[id .. ":" .. var] or 0) + 1 end,
    UnregisterVariableListener = function() end,
    RegisterDeviceEvent = function() end,
    RegisterSystemEvent = function() end,
    SendToDevice = function(_, id, command, params)
      c.sent[#c.sent + 1] = id .. " " .. command .. " " .. json.encode(params)
    end,
  }
  dofile(home .. "../HSLKeypad/driver.lua")

  --- Runs every pending timer set for `ms` (one-shot timers run once).
  function c.fire(ms)
    local due = {}
    for _, t in ipairs(c.timers) do
      if t.ms == ms and not t.cancelled and not t.done then due[#due + 1] = t end
    end
    for _, t in ipairs(due) do t.done = not t.repeating; t.fn() end
    return #due
  end
  function c.say(handle, msg) OnServerDataIn(handle, json.encode(msg) .. "\n") end
  function c.pair(handle)
    OnServerConnectionStatusChanged(handle, 8751, "ONLINE", "10.0.0.9")
    c.say(handle, { type = "hello", pairingCode = Agent.core.pairingCode, device = "Mac" })
  end
  function c.catalogs()
    local n, last = 0, nil
    for _, m in ipairs(c.lines) do if m.type == "catalog" then n = n + 1; last = m end end
    return n, last
  end
  return c
end

local PRESS_DOWN = '345 BUTTON_ACTION {"ACTION":1,"BUTTON_ID":1}'
local RELEASE_DOWN = '345 BUTTON_ACTION {"ACTION":0,"BUTTON_ID":1}'
local MINUTE, SETTLE = 60 * 1000, 2000

-- Hold-to-dim is let go when the Mac disconnects ---------------------------------
local c = controller()
OnDriverLateInit()
c.pair(1)
c.say(1, { type = "command", kind = "light", id = 345, action = "rampStart", direction = "down" })
check(#c.sent == 1 and c.sent[1] == PRESS_DOWN, "hold presses the dim button")
OnServerConnectionStatusChanged(1, 8751, "OFFLINE")
check(#c.sent == 2 and c.sent[2] == RELEASE_DOWN, "disconnect releases the same button")

-- Unpair All Macs -----------------------------------------------------------------
c = controller()
OnDriverLateInit()
local code = Agent.core.pairingCode
ExecuteCommand("LUA_ACTION", { ACTION = "UnpairAll" })
check(Agent.core.pairingCode ~= code and Properties["Pairing Code"] == Agent.core.pairingCode, "Unpair All shows a new pairing code")

-- A fan that isn't ready at startup -------------------------------------------------
c = controller()
c.fanReady = false
OnDriverLateInit()
check(Agent.fans[402].speeds == 3 and not c.listening["402:1000"], "fan not ready: generic speeds, nothing to listen to")
c.fanReady = true
ExecuteCommand("LUA_ACTION", { ACTION = "RefreshDevices" })
check(Agent.fans[402].speeds == 4 and #Agent.fans[402].speedNames == 4, "Refresh Devices reads the fan's real speeds")
check(c.listening["402:1000"] == 1 and c.listening["402:1001"] == 1, "Refresh Devices starts listening to the fan")
ExecuteCommand("LUA_ACTION", { ACTION = "RefreshDevices" })
check(c.listening["402:1000"] == 1 and c.listening["345:1000"] == 1, "refreshing again doesn't listen twice")
c.fanReady = false
ExecuteCommand("LUA_ACTION", { ACTION = "RefreshDevices" })
check(Agent.fans[402].speeds == 4 and next(Agent.fans[402].vars) ~= nil, "a fan that stops answering keeps what it said before")

c = controller()
c.fanReady = false
OnDriverLateInit()
c.fanReady = true
c.fire(MINUTE); c.fire(SETTLE)
check(Agent.fans[402].speeds == 4 and c.listening["402:1001"] == 1, "a late fan is picked up on its own within a minute")

-- Scene and macro edits, which have no documented event -------------------------------
c = controller()
OnDriverLateInit()
c.pair(1)
local before = c.catalogs()
local reads = c.itemReads
check(c.fire(MINUTE) == 1 and c.fire(SETTLE) == 0 and c.catalogs() == before, "nothing edited → nothing republished")
check(c.itemReads == reads, "the check doesn't re-read the project")
c.scenes[2] = { 1, "Movie Time" }
c.fire(MINUTE); c.fire(SETTLE)
local count, catalog = c.catalogs()
check(count == before + 1 and #catalog.scenes == 2, "a new scene is published")
c.macros[1][2] = "Good Night"
c.fire(MINUTE); c.fire(SETTLE)
count, catalog = c.catalogs()
check(count == before + 2 and catalog.macros[1].name == "Good Night", "a renamed macro is published")
c.agentsAnswer = false
c.fire(MINUTE); c.fire(SETTLE)
check(c.catalogs() == before + 2, "no answer isn't mistaken for everything being deleted")
c.agentsAnswer = true
c.scenes = {}
c.fire(MINUTE); c.fire(SETTLE)
count, catalog = c.catalogs()
check(count == before + 3 and #catalog.scenes == 0, "deleting the last scene is published")
