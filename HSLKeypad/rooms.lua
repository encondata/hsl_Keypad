-- HSL Keypad agent: controlling a room's media — play/pause, skip, volume, mute —
-- and following its state. Everything Control4 comes in through `deps`.
--
-- deps = {
--   call(name, ...)   -> ok, results…   (driver.lua's safe C4: call)
--   changed(roomId, state)              a followed room's state changed
-- }
--
-- What's known, and from where (see docs/CONTROL4-NOTES.md):
--   * Room variable IDs: DriverWorks "List of Room Variables".
--   * Room commands: not in the DriverWorks docs. Volume steps, mute toggle, PLAY
--     and PAUSE confirmed on OS 3.3.1; the rest are as other integrations send them.
--     Navigation (UP … CANCEL) is from the proxy docs, not yet tried.
--   * Play state: no variable covers every source. Some sources (or the driver
--     behind them) have PLAYING / PAUSED / STOPPED variables, and the Digital
--     Media agent reports its queues. For anything else it stays unknown.
--     PLAYPAUSE sent to such a source did nothing (OS 3.3.1), so one-key
--     play/pause alternates PAUSE and PLAY instead.
--
-- Never read or log the room's CURRENT MEDIA INFO variable (1031): it can carry
-- streaming-service tokens.

local Project = require("project")

local Rooms = {}
Rooms.__index = Rooms

Rooms.VARS = {
  [1000] = "selected",      -- CURRENT_SELECTED_DEVICE
  [1010] = "power",         -- POWER_STATE
  [1011] = "volume",        -- CURRENT_VOLUME
  [1016] = "discrete",      -- HAS_DISCRETE_VOLUME
  [1017] = "discreteMute",  -- HAS_DISCRETE_MUTE
  [1018] = "muted",         -- IS_MUTED
  [1036] = "playingAudio",  -- PLAYING_AUDIO_DEVICE: what Digital Media is playing
}
Rooms.DIGITAL_MEDIA, Rooms.QUEUE_VAR = 100002, 1006
Rooms.PLAY_VARS = { PLAYING = "playing", PAUSED = "paused", STOPPED = "stopped" }

-- Actions that are one room command.
Rooms.COMMANDS = {
  play = "PLAY", pause = "PAUSE", stop = "STOP", next = "SKIP_FWD", previous = "SKIP_REV",
  volumeUp = "PULSE_VOL_UP", volumeDown = "PULSE_VOL_DOWN",
  mute = "MUTE_ON", unmute = "MUTE_OFF", toggleMute = "MUTE_TOGGLE",
  off = "ROOM_OFF",
  -- The remote's navigation keys, which the room passes to whatever is selected.
  -- Back is CANCEL: Control4's own driver templates all handle that, none BACK.
  up = "UP", down = "DOWN", left = "LEFT", right = "RIGHT", ok = "ENTER", back = "CANCEL",
}

local FIELDS = { "on", "volume", "discrete", "muted", "playing", "source" }
local truthy = Project.truthy

function Rooms.new(deps)
  return setmetatable({
    deps = deps,
    rooms = {},    -- roomId -> { vars = { [name] = value }, last = state, paused = we paused it }
    players = {},  -- source device ID -> { owner = deviceId, vars = { [varId] = name }, values = {} }
  }, Rooms)
end

function Rooms:read(id, varId)
  local ok, value = self.deps.call("GetDeviceVariable", id, varId)
  if ok then return value end
end

--- Starts following a room the first time someone asks about it.
function Rooms:follow(id)
  local room = self.rooms[id]
  if room then return room end
  room = { vars = {} }
  self.rooms[id] = room
  for varId, name in pairs(Rooms.VARS) do room.vars[name] = self:read(id, varId) end
  room.last = self:state(id)
  for varId in pairs(Rooms.VARS) do self.deps.call("RegisterVariableListener", id, varId) end
  return room
end

-- Play state ------------------------------------------------------------------------

--- A device's PLAYING / PAUSED / STOPPED variables: { [varId] = name }, values.
function Rooms:playVariables(id)
  local vars, values = {}, {}
  local ok, list = self.deps.call("GetDeviceVariables", id)
  if not ok or type(list) ~= "table" then return vars, values end
  for key, v in pairs(list) do
    if type(v) == "table" then
      local name = Rooms.PLAY_VARS[tostring(v.name or v.Name)]
      local varId = tonumber(v.id or v.ID) or tonumber(key)
      if name and varId then vars[varId], values[name] = name, v.value or v.Value end
    end
  end
  return vars, values
end

--- Where a source's play state lives: on the source, or on the driver behind it
--- (GetDevices' `protocol`). Returns nil when it doesn't report one.
function Rooms:findPlayer(device)
  local vars, values = self:playVariables(device)
  if next(vars) then return { owner = device, vars = vars, values = values } end
  local ok, found = self.deps.call("GetDevices", { DeviceIds = tostring(device) })
  for id, d in pairs(ok and type(found) == "table" and found or {}) do
    if tonumber(id) == device and type(d) == "table" and type(d.protocol) == "table" then
      for driver in pairs(d.protocol) do
        driver = tonumber(driver)
        if driver then
          vars, values = self:playVariables(driver)
          if next(vars) then return { owner = driver, vars = vars, values = values } end
        end
      end
    end
  end
end

function Rooms:player(device)
  local player = self.players[device]
  if player then return player end
  if device == Rooms.DIGITAL_MEDIA then
    player = { owner = device, vars = { [Rooms.QUEUE_VAR] = "queue" }, values = { queue = self:read(device, Rooms.QUEUE_VAR) } }
  else
    player = self:findPlayer(device) or { vars = {}, values = {} }
  end
  self.players[device] = player
  for varId in pairs(player.vars) do self.deps.call("RegisterVariableListener", player.owner, varId) end
  return player
end

--- true, false, or nil when the source doesn't say.
function Rooms:playing(roomId, device)
  local values = self:player(device).values
  if device == Rooms.DIGITAL_MEDIA then
    local state = (Project.queueState(values.queue, roomId) or ""):lower()
    if state == "play" then return true end
    if state == "pause" or state == "stop" then return false end
    return nil
  end
  if truthy(values.playing) then return true end
  if truthy(values.paused) or truthy(values.stopped) then return false end
  return nil
end

-- State -------------------------------------------------------------------------------

--- { on, volume, discrete, muted, playing, source }; anything unknown is absent.
function Rooms:state(id)
  local vars = self:follow(id).vars
  local selected = tonumber(vars.selected) or 0
  local state = { on = truthy(vars.power) or selected > 0 }
  local volume = tonumber(vars.volume)
  if volume and volume >= 0 and volume <= 100 then state.volume = math.floor(volume + 0.5) end
  if vars.discrete ~= nil then state.discrete = truthy(vars.discrete) end
  -- With only a mute toggle, the room says "not muted" even while it is, so that
  -- answer means nothing there.
  if truthy(vars.muted) then
    state.muted = true
  elseif vars.muted ~= nil and (vars.discreteMute == nil or truthy(vars.discreteMute)) then
    state.muted = false
  end
  if selected > 0 then
    state.playing = self:playing(id, selected)
    local source = selected
    if selected == Rooms.DIGITAL_MEDIA then source = tonumber(vars.playingAudio) or 0 end
    if source > 0 then state.source = source end
  end
  return state
end

--- A variable changed. Returns true if it was one of ours.
function Rooms:variableChanged(id, varId, value)
  local affected, ours = {}, false
  local room = self.rooms[id]
  local name = room and Rooms.VARS[varId]
  if name then
    local before = room.vars[name]
    room.vars[name] = value
    if name == "selected" then
      if tostring(before) ~= tostring(value) then room.paused = nil end  -- a new source starts out playing
      -- A source that had no play state before may simply not have been ready.
      local player = self.players[tonumber(value) or 0]
      if player and next(player.vars) == nil then self.players[tonumber(value)] = nil end
    end
    affected[1], ours = id, true
  end
  for device, player in pairs(self.players) do
    if player.owner == id and player.vars[varId] then
      player.values[player.vars[varId]] = value
      ours = true
      for roomId, r in pairs(self.rooms) do
        if tonumber(r.vars.selected) == device then affected[#affected + 1] = roomId end
      end
    end
  end
  for _, roomId in ipairs(affected) do self:report(roomId) end
  return ours
end

--- Tells the agent about a room, unless nothing it shows is different.
function Rooms:report(id)
  local room, state = self.rooms[id], self:state(id)
  local last = room.last
  if last then
    local same = true
    for _, field in ipairs(FIELDS) do same = same and last[field] == state[field] end
    if same then return end
  end
  room.last = state
  self.deps.changed(id, state)
end

-- Commands ------------------------------------------------------------------------------

function Rooms:send(id, command, params)
  return (self.deps.call("SendToDevice", id, command, params or {}))
end

function Rooms:command(id, action, msg)
  if action == "playPause" then
    local playing = self:state(id).playing
    local room = self.rooms[id]
    if (tonumber(room.vars.selected) or 0) == 0 then return false, "Nothing is on in that room." end
    -- If the source doesn't say, go by what we last sent. After someone pauses it
    -- with another remote, the first press does nothing and the second one plays.
    if playing == nil then playing = not room.paused end
    action = playing and "pause" or "play"
  end
  if Rooms.COMMANDS[action] then
    local ok = self:send(id, Rooms.COMMANDS[action])
    if ok and (action == "pause" or action == "stop") then self:follow(id).paused = true end
    if ok and action == "play" then self:follow(id).paused = nil end
    return ok
  end
  if action == "volume" then
    local level = tonumber(msg.value)
    if not level or level ~= level then return false, "Volume needs a value from 0 to 100." end
    return self:send(id, "SET_VOLUME_LEVEL", { LEVEL = math.floor(math.max(0, math.min(100, level)) + 0.5) })
  end
  return false, "Rooms can't do “" .. tostring(action) .. "”."
end

return Rooms
