-- Room transport and volume (rooms.lua) against a fake `call`.
local Rooms = require("rooms")
local Project = require("project")

local KITCHEN, APPLE_TV, TV_DRIVER, CABLE, SPOTIFY = 12, 200, 1200, 201, 210
local QUEUE, MEDIA_INFO = 1006, 1031

local function queues(state, ...)
  local ids = {}
  for _, id in ipairs({ ... }) do ids[#ids + 1] = "<id>" .. id .. "</id>" end
  return "<queues><queue><id>5</id><state>" .. state .. "</state><rooms>" .. table.concat(ids) .. "</rooms></queue></queues>"
end

local function setup(vars)
  local h = { sent = {}, changes = {}, listening = {}, reads = {}, lookups = 0, playable = true }
  h.vars = {
    [KITCHEN] = { [1000] = "0", [1010] = "0", [1011] = "30", [1016] = "1", [1017] = "1", [1018] = "0", [1036] = "0" },
    [Rooms.DIGITAL_MEDIA] = { [QUEUE] = queues("Play", 14, KITCHEN) },
  }
  for k, v in pairs(vars or {}) do h.vars[KITCHEN][k] = v end
  local api = {
    GetDeviceVariable = function(id, varId) h.reads[varId] = true; return h.vars[id] and h.vars[id][varId] end,
    GetDeviceVariables = function(id)
      h.lookups = h.lookups + 1
      if id == TV_DRIVER and h.playable then
        return { [1005] = { name = "PLAYING", value = "1" }, [1006] = { name = "PAUSED", value = "0" }, [1007] = { name = "OTHER", value = "1" } }
      end
      return {}
    end,
    GetDevices = function(filter)
      if filter.DeviceIds == tostring(APPLE_TV) then return { [APPLE_TV] = { deviceName = "Apple TV", protocol = { [TV_DRIVER] = {} } } } end
      return { [tonumber(filter.DeviceIds)] = { deviceName = "Source" } }
    end,
    RegisterVariableListener = function(id, varId) h.listening[id .. ":" .. varId] = (h.listening[id .. ":" .. varId] or 0) + 1 end,
    SendToDevice = function(id, command, params) h.sent[#h.sent + 1] = id .. " " .. command .. (params.LEVEL and (" " .. params.LEVEL) or "") end,
  }
  h.rooms = Rooms.new({
    call = function(name, ...)
      if not api[name] then return false end
      return true, api[name](...)
    end,
    changed = function(id, state) h.changes[#h.changes + 1] = { id = id, state = state } end,
  })
  function h.set(id, varId, value)
    h.vars[id] = h.vars[id] or {}
    h.vars[id][varId] = value
    return h.rooms:variableChanged(id, varId, value)
  end
  function h.run(action, value)
    local n = #h.sent
    local ok, message = h.rooms:command(KITCHEN, action, { value = value })
    return h.sent[n + 1], ok, message
  end
  return h
end

-- State -------------------------------------------------------------------------------
local h = setup()
local s = h.rooms:state(KITCHEN)
check(s.on == false and s.volume == 30 and s.discrete == true and s.muted == false, "room off: volume and mute known")
check(s.playing == nil and s.source == nil, "room off: nothing playing")
check(h.listening["12:1011"] == 1 and h.listening["12:1018"] == 1, "follows the room's variables")
h.rooms:state(KITCHEN)
check(h.listening["12:1011"] == 1, "follows each room once")
check(not h.reads[MEDIA_INFO] and Rooms.VARS[MEDIA_INFO] == nil, "never reads the media info, which can hold tokens")

check(h.set(KITCHEN, 1011, "42") == true and #h.changes == 1 and h.changes[1].state.volume == 42, "a volume change is reported")
h.set(KITCHEN, 1011, "42")
check(#h.changes == 1, "the same value again isn't")
h.set(KITCHEN, 1018, "True")
check(h.changes[2].state.muted == true, "mute is reported")
check(h.set(KITCHEN, 1002, "200") == false and h.set(345, 1000, "1") == false, "other variables are left to the rest of the agent")

h = setup({ [1017] = "0" })  -- OS 3.3.1, a TV with only a mute toggle: IS_MUTED stayed 0 while muted
check(h.rooms:state(KITCHEN).muted == nil, "a room that can't tell whether it's muted doesn't claim it isn't")
h.set(KITCHEN, 1018, "1")
check(h.rooms:state(KITCHEN).muted == true, "but a yes is believed")

h = setup({ [1011] = "", [1016] = "False" })
s = h.rooms:state(KITCHEN)
check(s.volume == nil and s.discrete == false, "a room with no volume level says so")
h = setup({ [1011] = "-1" })  -- as OS 3.3.1 reports a TV's volume
check(h.rooms:state(KITCHEN).volume == nil and h.rooms:state(KITCHEN).discrete == true, "volume -1 means no level")
h = setup({ [1011] = "4294967295" })
check(h.rooms:state(KITCHEN).volume == nil, "a nonsense volume is left out")

-- Play state -------------------------------------------------------------------------------
h = setup()
h.rooms:state(KITCHEN)
h.set(KITCHEN, 1000, tostring(APPLE_TV))
s = h.rooms:state(KITCHEN)
check(s.on == true and s.source == APPLE_TV and s.playing == true, "play state found on the driver behind the source")
check(h.listening["1200:1005"] == 1 and h.listening["1200:1006"] == 1 and not h.listening["1200:1007"], "follows only its play variables")
local before = #h.changes
h.set(TV_DRIVER, 1005, "0"); h.set(TV_DRIVER, 1006, "1")
check(#h.changes == before + 2 and h.changes[#h.changes].state.playing == false, "pausing at the source is reported")
h.set(TV_DRIVER, 1006, "0")
check(h.rooms:state(KITCHEN).playing == nil, "neither playing nor paused → unknown")

h = setup({ [1000] = tostring(CABLE) })
h.rooms:state(KITCHEN)
local lookups = h.lookups
h.set(KITCHEN, 1011, "31"); h.set(KITCHEN, 1011, "32")
check(h.rooms:state(KITCHEN).playing == nil and h.lookups == lookups, "a source with no play state isn't looked up on every volume step")

h = setup({ [1000] = tostring(APPLE_TV) })
h.playable = false
check(h.rooms:state(KITCHEN).playing == nil, "source not ready: unknown")
h.playable = true
h.set(KITCHEN, 1000, "0"); h.set(KITCHEN, 1000, tostring(APPLE_TV))
check(h.rooms:state(KITCHEN).playing == true, "looked up again the next time it's selected")

h = setup({ [1000] = tostring(Rooms.DIGITAL_MEDIA), [1036] = tostring(SPOTIFY) })
s = h.rooms:state(KITCHEN)
check(s.playing == true and s.source == SPOTIFY, "Digital Media: state from its queue, source from what it's playing")
h.set(Rooms.DIGITAL_MEDIA, QUEUE, queues("Pause", KITCHEN))
check(#h.changes == 1 and h.changes[1].state.playing == false, "Digital Media pause is reported")

check(Project.queueState(queues("Play", 14), 12) == nil, "a queue in another room doesn't count")
check(Project.queueState(queues("Play", 14):gsub("<", "&lt;"):gsub(">", "&gt;"), 14) == "Play", "escaped queue XML is read too")
check(Project.queueState(nil, 12) == nil and Project.queueState("", 12) == nil, "no queues")

-- Commands ---------------------------------------------------------------------------------
h = setup({ [1000] = tostring(APPLE_TV) })
for action, command in pairs({ play = "PLAY", pause = "PAUSE", stop = "STOP", next = "SKIP_FWD", previous = "SKIP_REV", volumeUp = "PULSE_VOL_UP",
    volumeDown = "PULSE_VOL_DOWN", mute = "MUTE_ON", unmute = "MUTE_OFF", toggleMute = "MUTE_TOGGLE", off = "ROOM_OFF",
    up = "UP", down = "DOWN", left = "LEFT", right = "RIGHT", ok = "ENTER", back = "CANCEL" }) do
  check(h.run(action) == "12 " .. command, action .. " → " .. command)
end
check(h.run("volume", 35) == "12 SET_VOLUME_LEVEL 35", "set volume")
check(h.run("volume", 250) == "12 SET_VOLUME_LEVEL 100" and h.run("volume", -5) == "12 SET_VOLUME_LEVEL 0", "volume is kept within 0–100")
for _, bad in ipairs({ "loud", 0 / 0, {} }) do
  local sent, ok = h.run("volume", type(bad) ~= "table" and bad or nil)
  check(sent == nil and ok == false, "a missing or bad volume is refused, not taken as 0")
end
local sent, ok = h.run("explode")
check(sent == nil and ok == false, "unknown room action refused")

check(h.run("playPause") == "12 PAUSE", "play/pause while playing → PAUSE")
h.set(TV_DRIVER, 1005, "0"); h.set(TV_DRIVER, 1006, "1")
check(h.run("playPause") == "12 PLAY", "play/pause while paused → PLAY")
h = setup({ [1000] = tostring(CABLE) })
check(h.run("playPause") == "12 PAUSE" and h.run("playPause") == "12 PLAY" and h.run("playPause") == "12 PAUSE",
  "play/pause with no known state alternates, starting with PAUSE")
h.set(KITCHEN, 1000, tostring(CABLE))
check(h.run("playPause") == "12 PLAY", "the same source reported again doesn't forget the pause")
h.run("pause")
h.set(KITCHEN, 1000, "0"); h.set(KITCHEN, 1000, tostring(CABLE))
check(h.run("playPause") == "12 PAUSE", "a newly selected source starts out playing")
h = setup({ [1000] = tostring(CABLE) })
h.run("pause")
check(h.run("playPause") == "12 PLAY", "a separate pause counts, even in a room nobody was following")
h.run("stop")
check(h.run("playPause") == "12 PLAY", "play/pause after stop plays")
h.run("pause"); h.run("play")
check(h.run("playPause") == "12 PAUSE", "play/pause after play pauses")
check(h.rooms:state(KITCHEN).playing == nil, "what we assume is never reported as known")
h = setup()
local nothing, okOff, message = h.run("playPause")
check(nothing == nil and okOff == false and message:find("Nothing is on"), "play/pause in a room that's off does nothing and says why")
