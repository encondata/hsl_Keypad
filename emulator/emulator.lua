-- A fake Control4 controller that runs the real HSL Keypad agent
-- (../HSLKeypad/driver.lua) on a Mac. Started by bridge.swift, which owns
-- the TCP port and timers; see the protocol at the top of bridge.swift.
--
-- Environment:
--   HSL_EMU_PRODUCTION  act like a production package (no developer tools)
--   HSL_EMU_LEGACY    act like the legacy package (legacy/flavor.lua)
--   HSL_EMU_PORT      agent Port property (default 8751)
--   HSL_EMU_CODEFILE  write the current pairing code here (for tests)
--   HSL_EMU_OS        reported OS version (default 3.4.3.0)
--
-- Console commands (type into the bridge): help, props, level <id> <0-100>,
-- fan <id> <speed>, scene <id> on|off, watch|listen <room> <device>,
-- roomoff <room>, rename <id> <name>, add <light|fan> <roomId> <name>,
-- volume <room> <0-100>, mute <room> on|off, playing <device> on|off,
-- addscene <name>, addmacro <name>, remove <id>, action <ActionCommand>,
-- set <Property> <value>

local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
package.path = here .. "../HSLKeypad/?.lua;" .. package.path
if os.getenv("HSL_EMU_LEGACY") then package.path = here .. "../legacy/?.lua;" .. package.path end
local json = require("json")

local out = io.stdout
local function emit(line) out:write(line, "\n"); out:flush() end

-- print() inside the agent goes to the bridge log, not the protocol stream.
print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
  emit("LOG " .. table.concat(parts, " "))
end

-- Simulated project ------------------------------------------------------------

local rooms = { [12] = "Kitchen", [14] = "Living Room" }
local devicesById = {}
local function addDevice(id, kind, room, name, extra)
  local d = { id = id, kind = kind, roomId = room, name = name, vars = {} }
  if kind == "light" then
    d.vars[1000] = { name = "LIGHT_STATE", value = "0" }
    d.vars[1001] = { name = "Brightness Percent", value = "0" }
    d.dimmer = extra ~= false
  else
    d.vars[1100] = { name = "IS_ON", value = "0" }  -- X4 names
    d.vars[1101] = { name = "CURRENT_SPEED", value = "0" }
  end
  devicesById[id] = d
  return d
end
addDevice(345, "light", 12, "Cans")
addDevice(346, "light", 12, "Pendants")
addDevice(350, "light", 14, "Lamps", false)
addDevice(402, "fan", 14, "Family Fan")
local nextDeviceId = 500

-- Agents, scenes, macros, rooms and media sources.
local AL_AGENT, MACRO_AGENT = 100, 101
local scenes = { [3] = { name = "Movie Time", active = false }, [4] = { name = "All Off", active = false } }
local macros = { [7] = "Goodnight", [8] = "Leave & Lock" }
local mediaNames = { [200] = "Apple TV", [201] = "Cable Box", [210] = "Spotify", [211] = "Sonos" }
rooms[16] = "Office"
-- Room variables: 1000 selected, 1001 audio, 1002 video, 1010 power, 1011 volume,
-- 1016 discrete volume, 1017 discrete mute, 1018 muted, 1036 playing audio device.
-- The Living Room is like a TV on OS 3.3.1: it has no volume level (-1), only a mute
-- toggle, and never says it's muted.
local roomMedia = {}
for _, room in ipairs({ 12, 14, 16 }) do
  roomMedia[room] = { [1000] = "0", [1001] = "0", [1002] = "0", [1010] = "0", [1011] = room == 14 and "-1" or "30",
                      [1016] = room == 14 and "0" or "1", [1017] = room == 14 and "0" or "1", [1018] = "0", [1036] = "0" }
end
-- Play state, three ways: the Apple TV's driver (1200) has PLAYING / PAUSED
-- variables, Spotify plays through the Digital Media agent's queue, and the Cable
-- Box and Sonos say nothing.
local APPLE_TV, APPLE_TV_DRIVER, DIGITAL_MEDIA = 200, 1200, 100002
local VIA_DIGITAL_MEDIA = { [210] = true }
local playing = {}  -- source -> true / false
local deviceEvents = {}

-- Properties from driver.xml defaults ----------------------------------------------

Properties = {}
local driverXml
do
  local f = assert(io.open(here .. "../HSLKeypad/driver.xml"))
  driverXml = f:read("*a")
  f:close()
  for block in driverXml:gmatch("<property>(.-)</property>") do
    local name = block:match("<name>(.-)</name>")
    if name then Properties[name] = block:match("<default>(.-)</default>") or "" end
  end
end
Properties["Port"] = os.getenv("HSL_EMU_PORT") or Properties["Port"]

-- Fake C4 API ----------------------------------------------------------------------

C4 = {}
C4SystemEvents = { OnItemAdded = 1, OnItemRemoved = 2, OnItemNameChanged = 3, OnItemMoved = 12 }

local persisted, listeners, systemEvents = {}, {}, {}
local timers, nextTimer = {}, 1
local serverPort
local buffers = {}  -- handle -> partial data (real C4 delivers whole delimited messages)

function C4:PersistGetValue(name) return persisted[name] end
function C4:PersistSetValue(name, value) persisted[name] = value end

function C4:UpdateProperty(name, value)
  Properties[name] = value
  if name == "Pairing Code" and os.getenv("HSL_EMU_CODEFILE") then
    local f = io.open(os.getenv("HSL_EMU_CODEFILE"), "w")
    if f then f:write(value); f:close() end
  end
  emit("LOG property " .. name .. " = " .. tostring(value))
end

function C4:SetTimer(ms, fn, repeating)
  local id = tostring(nextTimer)
  nextTimer = nextTimer + 1
  local timer = { id = id }
  function timer:Cancel()
    timers[id] = nil
    emit("CANCEL " .. id)
  end
  timers[id] = { fn = fn, ms = ms, repeating = repeating, obj = timer }
  emit("TIMER " .. id .. " " .. math.max(0, math.floor(ms)))
  return timer
end

function C4:CreateServer(port, delimiter)
  serverPort = tonumber(port)
  emit("LISTEN " .. serverPort)
  return true
end
function C4:DestroyServer() serverPort = nil end
function C4:ServerSend(handle, data) emit("SEND " .. handle .. " " .. json.encode(data)) end
function C4:ServerCloseClient(handle) emit("CLOSE " .. handle) end

function C4:GetDeviceID() return 9001 end

-- driver.xml root-level values, like the real GetDriverConfigInfo.
function C4:GetDriverConfigInfo(tag)
  return driverXml:match("<" .. tag .. ">(.-)</" .. tag .. ">")
end

-- C4:url() with a canned GitHub releases reply. HSL_EMU_LATEST sets the newest
-- published version (default 9.9.9); "offline" simulates a network error.
function C4:url()
  local transfer = {}
  function transfer:OnDone(fn) self.done = fn; return self end
  function transfer:SetOptions() return self end
  function transfer:Get(url, headers)
    local latest = os.getenv("HSL_EMU_LATEST") or "9.9.9"
    C4:SetTimer(50, function()
      if latest == "offline" then
        self.done(self, {}, 6, "Couldn't resolve host name")
        return
      end
      local base = "https://github.com/encondata/hsl_Keypad/releases"
      local body = json.encode(json.array({
        { tag_name = "v" .. latest, name = "HSL Keypad " .. latest, draft = false, prerelease = true,
          html_url = base .. "/tag/v" .. latest,
          assets = json.array({
            { name = "HSLKeypad.c4z", browser_download_url = base .. "/download/v" .. latest .. "/HSLKeypad.c4z" },
            { name = "HSLKeypad-legacy.c4z", browser_download_url = base .. "/download/v" .. latest .. "/HSLKeypad-legacy.c4z" },
          }) },
        { tag_name = "v0.0.1", draft = false, html_url = base .. "/tag/v0.0.1", assets = json.array({}) },
      }))
      self.done(self, { { code = 200, body = body, headers = {} } }, 0, nil)
    end, false)
    return self
  end
  return transfer
end
function C4:GetVersionInfo() return { version = os.getenv("HSL_EMU_OS") or "3.4.3.0" } end
function C4:GetControllerNetworkAddress() return "127.0.0.1" end
local function xmlEscape(s) return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")) end
-- A room's project state, shaped like X4's: escaped XML in <state>, with every
-- device in each Ordered*List and a hidden flag (0 = shown in Navigator), plus
-- Navigator's built-in entries (IDs near 2^32).
local function roomState(watch, listen)
  local function list(tag, shown)
    local parts = {}
    for _, id in ipairs({ 200, 201, 210, 211, 4294966295 }) do
      local order = 4294967295
      for i, s in ipairs(shown) do if s == id then order = i end end
      local hidden = (order == 4294967295 and id < 100000) and 1 or 0
      parts[#parts + 1] = "<device><deviceid>" .. id .. "</deviceid><order>" .. order .. "</order><hidden>" .. hidden .. "</hidden></device>"
    end
    return "<" .. tag .. ">" .. table.concat(parts) .. "</" .. tag .. ">"
  end
  local xml = "<RoomDeviceData><RoomDeviceDataVersion>1.0.0.3</RoomDeviceDataVersion>"
    .. list("OrderedWatchList", watch) .. list("OrderedListenList", listen)
    .. "<OrderedMovieList><device><deviceid>201</deviceid><order>1</order><hidden>0</hidden></device></OrderedMovieList>"
    .. "</RoomDeviceData>"
  return "<state>" .. xmlEscape(xml) .. "</state>"
end
function C4:GetProjectItems(filter)
  if filter == "LOCATIONS" then
    local function room(id, name, watch, listen)
      return "<item><id>" .. id .. "</id><name>" .. name .. "</name><type>8</type><itemdata><config_data_file>roomdevice.c4i</config_data_file></itemdata>"
        .. roomState(watch, listen) .. "</item>"
    end
    return "<item><id>1</id><name>Home</name><type>2</type><itemdata/><subitems>"
      .. room(12, "Kitchen", { 200 }, { 210, 200 })  -- Apple TV is a Watch and a Listen source, as on X4
      .. room(14, "Living Room", { 201 }, { 211 })
      .. room(16, "Office", {}, {})
      .. "</subitems></item>"
  end
  return "<item><id>100</id><name>Advanced Lighting</name><type>9</type><itemdata><config_data_file>control4_agent_adv_lighting.c4i</config_data_file></itemdata></item>"
    .. "<item><id>101</id><name>Macros</name><type>9</type><itemdata><config_data_file>control4_agent_macros.c4i</config_data_file></itemdata></item>"
end

function C4:GetDevicesByC4iName() return {} end  -- force the by-name fallback

-- X4 returns nothing here; the agent must name sources via GetDevices.
function C4:GetDeviceDisplayName(id) end

function C4:SendUIRequest(id, request)
  id = tonumber(id)
  if id == AL_AGENT and request == "GET_SCENE_LIST" then  -- X4's reply shape
    local parts = {}
    for sid, s in pairs(scenes) do
      parts[#parts + 1] = "<scene_info><scene_id>" .. sid .. "</scene_id><name>" .. xmlEscape(s.name) .. "</name><ramp_capable>True</ramp_capable><is_active>"
        .. (s.active and "True" or "False") .. "</is_active></scene_info>"
    end
    return "<scene_list>" .. table.concat(parts) .. "</scene_list>"
  end
  local fan = devicesById[id]
  if fan and fan.kind == "fan" and request == "GET_SETUP" then  -- X4 fan proxy reply
    return "<fan_setup><speeds_count>4</speeds_count><speed_names>Low,Medium,Medium High,High</speed_names><can_reverse>False</can_reverse></fan_setup>"
  end
  if id == MACRO_AGENT and request == "GET_MACROS" then
    local parts = {}
    for mid, name in pairs(macros) do parts[#parts + 1] = "<macro><id>" .. mid .. "</id><name>" .. xmlEscape(name) .. "</name></macro>" end
    return "<macros>" .. table.concat(parts) .. "</macros>"
  end
  return nil  -- X4 answers unknown requests with nothing
end

function C4:RegisterDeviceEvent(id, eventId) deviceEvents[tonumber(id) .. ":" .. tonumber(eventId)] = true end
function C4:RegisterSystemEvent(eventId, deviceId) systemEvents[eventId] = true end

function C4:GetDevices(filter)
  local files = (filter and filter.C4iNames) or ""
  local result = {}
  if filter and filter.DeviceIds then
    for id in tostring(filter.DeviceIds):gmatch("%d+") do
      id = tonumber(id)
      local name = mediaNames[id] or (devicesById[id] and devicesById[id].name)
      if name then result[id] = { deviceName = name } end
      if id == APPLE_TV then result[id].protocol = { [APPLE_TV_DRIVER] = { deviceName = name, driverFileName = "appletv.c4z" } } end
    end
    return result
  end
  for id, d in pairs(devicesById) do
    local file = d.kind == "light" and "light_v2.c4i" or "fan.c4i"
    if files:find(d.kind == "light" and "light_v2" or "fan", 1, true) then
      result[id] = { deviceName = d.name, driverFileName = file, roomId = d.roomId, roomName = rooms[d.roomId] }
    end
  end
  return result
end

local function playVariable(id, varId)
  if id == APPLE_TV_DRIVER then
    if varId == 1000 then return playing[APPLE_TV] == true and "1" or "0" end
    if varId == 1001 then return playing[APPLE_TV] == false and "1" or "0" end
  elseif id == DIGITAL_MEDIA and varId == 1006 then
    local queues = {}
    for room, vars in pairs(roomMedia) do
      local device = tonumber(vars[1036])
      if vars[1000] == tostring(DIGITAL_MEDIA) then
        queues[#queues + 1] = "<queue><id>" .. room .. "</id><state>" .. (playing[device] and "Play" or "Pause")
          .. "</state><rooms><id>" .. room .. "</id></rooms></queue>"
      end
    end
    return "<queues>" .. table.concat(queues) .. "</queues>"
  end
end

function C4:GetDeviceVariables(id)
  if id == APPLE_TV_DRIVER then
    return { [1000] = { name = "PLAYING", value = playVariable(id, 1000) }, [1001] = { name = "PAUSED", value = playVariable(id, 1001) } }
  end
  local d = devicesById[id]
  if not d then return nil end
  local out = {}
  for varId, v in pairs(d.vars) do out[varId] = { name = v.name, value = v.value } end
  return out
end

function C4:GetDeviceVariable(id, varId)
  id, varId = tonumber(id), tonumber(varId)
  if roomMedia[id] then return roomMedia[id][varId] end
  if playVariable(id, varId) then return playVariable(id, varId) end
  local d = devicesById[id]
  return d and d.vars[varId] and d.vars[varId].value or nil
end

local function later(ms, fn) return C4:SetTimer(ms, function() fn() end, false) end

function C4:RegisterVariableListener(id, varId)
  listeners[id .. ":" .. varId] = true
  -- Docs: fires once right after registering with the current value.
  later(0, function()
    local value = C4:GetDeviceVariable(id, varId)
    if value ~= nil and OnWatchedVariableChanged then OnWatchedVariableChanged(id, varId, value) end
  end)
end
function C4:UnregisterVariableListener(id, varId) listeners[id .. ":" .. varId] = nil end

local function setVar(d, varId, value)
  value = tostring(value)
  if d.vars[varId].value == value then return end
  d.vars[varId].value = value
  if listeners[d.id .. ":" .. varId] and OnWatchedVariableChanged then
    OnWatchedVariableChanged(d.id, varId, value)
  end
end

local function setLevel(d, level)
  level = math.max(0, math.min(100, math.floor(level)))
  if not d.dimmer then level = level > 0 and 100 or 0 end
  setVar(d, 1001, level)
  setVar(d, 1000, level > 0 and "1" or "0")
end

local function setFan(d, speed)
  setVar(d, 1101, speed)
  setVar(d, 1100, speed > 0 and "1" or "0")
end

-- light_v2 button handling: click = on/off, hold = ramp until released.
local held = {}  -- deviceId -> { button, holdTimer, rampTimer }
local function setRoom(room, varId, value)
  value = tostring(value)
  if roomMedia[room][varId] == value then return end
  roomMedia[room][varId] = value
  if listeners[room .. ":" .. varId] and OnWatchedVariableChanged then OnWatchedVariableChanged(room, varId, value) end
end

local function setPlaying(device, on)
  playing[device] = on
  local owner = VIA_DIGITAL_MEDIA[device] and DIGITAL_MEDIA or APPLE_TV_DRIVER
  for _, varId in ipairs(owner == DIGITAL_MEDIA and { 1006 } or { 1000, 1001 }) do
    if listeners[owner .. ":" .. varId] and OnWatchedVariableChanged then OnWatchedVariableChanged(owner, varId, playVariable(owner, varId)) end
  end
  print((mediaNames[device] or device) .. (on and " playing" or " paused"))
end

-- Turns a room on to a source (0 = off); what it selects starts playing.
local function selectSource(room, device, video)
  local viaQueue = VIA_DIGITAL_MEDIA[device]
  setRoom(room, 1002, video and device or 0)
  setRoom(room, 1001, device)
  setRoom(room, 1036, viaQueue and device or 0)
  setRoom(room, 1000, viaQueue and DIGITAL_MEDIA or device)
  setRoom(room, 1010, device > 0 and 1 or 0)
  if device > 0 then setPlaying(device, true) end
end

local function roomSource(room)
  local selected = tonumber(roomMedia[room][1000])
  return selected == DIGITAL_MEDIA and tonumber(roomMedia[room][1036]) or selected
end

local function setScene(sceneId, active)
  local scene = scenes[sceneId]
  if not scene then return end
  scene.active = active
  local event = sceneId * 5 + (active and 0 or 1)
  if deviceEvents[AL_AGENT .. ":" .. event] and OnDeviceEvent then OnDeviceEvent(AL_AGENT, event) end
end

function C4:SendToDevice(id, command, params)
  id = tonumber(id)
  params = params or {}
  if id == AL_AGENT then
    local sceneId = tonumber(params.SCENE_ID)
    local scene = scenes[sceneId]
    if not scene then return end
    if command == "ACTIVATE_SCENE" then setScene(sceneId, true)
    elseif command == "DEACTIVATE_SCENE" then setScene(sceneId, false)
    elseif command == "TOGGLE_SCENE" then setScene(sceneId, not scene.active)
    end
    return
  end
  if id == MACRO_AGENT then
    local macroId = tonumber(params.id)  -- X4 only accepts lowercase id
    if command == "EXECUTE_MACRO" and macros[macroId] then print("macro " .. macroId .. " (" .. macros[macroId] .. ") ran") end
    return
  end
  if roomMedia[id] then
    local device = tonumber(params.deviceid or params.DEVICEID) or 0
    local volume = tonumber(roomMedia[id][1011])
    if volume and volume < 0 then volume = nil end
    local function mute(v) if roomMedia[id][1017] == "1" then setRoom(id, 1018, v) end end
    local function level(v) if volume then setRoom(id, 1011, math.max(0, math.min(100, v))) end end
    if command == "SELECT_VIDEO_DEVICE" then selectSource(id, device, true)
    elseif command == "SELECT_AUDIO_DEVICE" then selectSource(id, device, false)
    elseif command == "ROOM_OFF" then selectSource(id, 0, false)
    elseif command == "SET_VOLUME_LEVEL" then level(tonumber(params.LEVEL) or volume)
    elseif command == "PULSE_VOL_UP" then level((volume or 0) + 2)
    elseif command == "PULSE_VOL_DOWN" then level((volume or 0) - 2)
    elseif command == "MUTE_ON" then mute(1)
    elseif command == "MUTE_OFF" then mute(0)
    elseif command == "MUTE_TOGGLE" then mute(roomMedia[id][1018] == "1" and 0 or 1)
    elseif (command == "PLAY" or command == "PAUSE") and roomSource(id) > 0 then setPlaying(roomSource(id), command == "PLAY")
    end
    print("room " .. id .. " <- " .. command)
    return
  end
  local d = devicesById[id]
  if not d then return end
  if d.kind == "light" then
    local level = tonumber(d.vars[1001].value) or 0
    if command == "TOGGLE" then setLevel(d, level > 0 and 0 or 100)
    elseif command == "SET_BRIGHTNESS_TARGET" then setLevel(d, tonumber(params.LIGHT_BRIGHTNESS_TARGET or params.LEVEL) or level)
    elseif command == "SET_BRIGHTNESS_STOP" then
      if held[d.id] and held[d.id].rampTimer then held[d.id].rampTimer:Cancel() end
    elseif command == "BUTTON_ACTION" then
      local button, action = tonumber(params.BUTTON_ID), tonumber(params.ACTION)
      local h = held[d.id]
      if action == 1 then  -- press: start ramping after a short hold
        if h and h.rampTimer then h.rampTimer:Cancel() end
        h = { button = button }
        held[d.id] = h
        h.holdTimer = later(300, function()
          h.holdTimer = nil
          h.rampTimer = C4:SetTimer(100, function()
            local current = tonumber(d.vars[1001].value) or 0
            setLevel(d, current + (button == 0 and 5 or -5))
          end, true)
        end)
      elseif action == 2 then  -- release after click
        if h and h.holdTimer then h.holdTimer:Cancel() end
        if h and h.rampTimer then h.rampTimer:Cancel() end
        held[d.id] = nil
        setLevel(d, button == 0 and 100 or 0)
      elseif action == 0 then  -- release after hold
        if h and h.holdTimer then h.holdTimer:Cancel() end
        if h and h.rampTimer then h.rampTimer:Cancel() end
        held[d.id] = nil
      end
    end
  else
    local speed = tonumber(d.vars[1101].value) or 0
    if command == "ON" then setFan(d, speed > 0 and speed or 2)
    elseif command == "OFF" then setFan(d, 0)
    elseif command == "TOGGLE" then setFan(d, speed > 0 and 0 or 2)
    elseif command == "SET_SPEED" then setFan(d, tonumber(params.SPEED) or speed)
    end
  end
end

-- Load the real agent -----------------------------------------------------------

-- HSL_EMU_PRODUCTION=1 behaves like a production package (no devtools.lua).
if os.getenv("HSL_EMU_PRODUCTION") then
  package.preload["devtools"] = function() error("not in production packages") end
end
dofile(here .. "../HSLKeypad/driver.lua")
if OnDriverInit then OnDriverInit("DIT_ADDED") end
if OnDriverLateInit then OnDriverLateInit("DIT_ADDED") end

-- Console -------------------------------------------------------------------------

local function projectChanged(eventName)
  if OnSystemEvent and systemEvents[C4SystemEvents[eventName]] then OnSystemEvent(eventName) end
end

local function console(text)
  local cmd, rest = text:match("^(%S+)%s*(.*)$")
  if cmd == "help" then
    print("commands: props | level <id> <0-100> | fan <id> <speed> | scene <id> on|off | watch <room> <device> | listen <room> <device> | roomoff <room> | rename <id> <name> | add <light|fan> <roomId> <name> | volume <room> <0-100> | mute <room> on|off | playing <device> on|off | addscene <name> | addmacro <name> | remove <id> | action <Command> | set <Property> <value>")
  elseif cmd == "props" then
    local names = {}
    for k in pairs(Properties) do names[#names + 1] = k end
    table.sort(names)
    for _, k in ipairs(names) do print(k .. " = " .. tostring(Properties[k])) end
  elseif cmd == "level" then
    local id, v = rest:match("^(%d+)%s+(%d+)$")
    local d = devicesById[tonumber(id)]
    if d and d.kind == "light" then setLevel(d, tonumber(v)) end
  elseif cmd == "fan" then
    local id, v = rest:match("^(%d+)%s+(%d+)$")
    local d = devicesById[tonumber(id)]
    if d and d.kind == "fan" then setFan(d, tonumber(v)) end
  elseif cmd == "rename" then
    local id, name = rest:match("^(%d+)%s+(.+)$")
    local d = devicesById[tonumber(id)]
    if d then d.name = name; projectChanged("OnItemNameChanged") end
  elseif cmd == "add" then
    local kind, room, name = rest:match("^(%a+)%s+(%d+)%s+(.+)$")
    if kind == "light" or kind == "fan" then
      addDevice(nextDeviceId, kind, tonumber(room), name)
      print("added " .. kind .. " " .. nextDeviceId)
      nextDeviceId = nextDeviceId + 1
      projectChanged("OnItemAdded")
    end
  elseif (cmd == "addscene" or cmd == "addmacro") and rest ~= "" then
    -- Like Composer: no project-change event; the agent finds it within a minute.
    local id = 20
    while scenes[id] or macros[id] do id = id + 1 end
    if cmd == "addscene" then scenes[id] = { name = rest, active = false } else macros[id] = rest end
    print("added " .. cmd:sub(4) .. " " .. id)
  elseif cmd == "remove" then
    local id = tonumber(rest)
    if devicesById[id] then devicesById[id] = nil; projectChanged("OnItemRemoved") end
  elseif cmd == "scene" then  -- scene <id> on|off   (e.g. from a wall keypad)
    local id, state = rest:match("^(%d+)%s+(%a+)$")
    setScene(tonumber(id), state == "on")
  elseif cmd == "watch" or cmd == "listen" then  -- watch <room> <device>
    local room, device = rest:match("^(%d+)%s+(%d+)$")
    room, device = tonumber(room), tonumber(device)
    if roomMedia[room] then
      C4:SendToDevice(room, cmd == "watch" and "SELECT_VIDEO_DEVICE" or "SELECT_AUDIO_DEVICE", { deviceid = device })
    end
  elseif cmd == "roomoff" then
    local room = tonumber(rest)
    if roomMedia[room] then C4:SendToDevice(room, "ROOM_OFF") end
  elseif cmd == "volume" then  -- as if from a remote in the room
    local room, v = rest:match("^(%d+)%s+(%d+)$")
    room = tonumber(room)
    if roomMedia[room] then setRoom(room, 1011, math.min(100, tonumber(v))) end
  elseif cmd == "mute" then
    local room, state = rest:match("^(%d+)%s+(%a+)$")
    room = tonumber(room)
    if roomMedia[room] then setRoom(room, 1018, state == "on" and 1 or 0) end
  elseif cmd == "playing" then
    local device, state = rest:match("^(%d+)%s+(%a+)$")
    device = tonumber(device)
    if mediaNames[device] then setPlaying(device, state == "on") end
  elseif cmd == "eval" then  -- eval <lua>  (emulator only: inspect the agent, e.g. eval print(Agent.roomMedia[12].video))
    local fn, err = loadstring(rest)
    if not fn then print("eval: " .. tostring(err)) else local ok, e = pcall(fn); if not ok then print("eval: " .. tostring(e)) end end
  elseif cmd == "action" then
    if ExecuteCommand then ExecuteCommand("LUA_ACTION", { ACTION = rest }) end
  elseif cmd == "set" then
    local name, value = rest:match("^(.-)%s*=%s*(.*)$")
    if not name then name, value = rest:match("^(%S+)%s+(.*)$") end
    if name then
      Properties[name] = value
      if OnPropertyChanged then OnPropertyChanged(name) end
    end
  else
    print("unknown command: " .. text .. " (try help)")
  end
end

-- Event loop: one line per event from the bridge ----------------------------------

for line in io.stdin:lines() do
  local kind, rest = line:match("^(%S+)%s*(.*)$")
  local ok, err = pcall(function()
    if kind == "CONNECT" then
      local handle, address = rest:match("^(%d+)%s*(.*)$")
      handle = tonumber(handle)
      buffers[handle] = ""
      OnServerConnectionStatusChanged(handle, serverPort, "ONLINE", address)
    elseif kind == "DATA" then
      local handle, payload = rest:match("^(%d+)%s+(.*)$")
      handle = tonumber(handle)
      buffers[handle] = (buffers[handle] or "") .. json.decode(payload)
      while true do
        local nl = buffers[handle]:find("\n", 1, true)
        if not nl then break end
        local message = buffers[handle]:sub(1, nl)  -- delimiter included, like C4
        buffers[handle] = buffers[handle]:sub(nl + 1)
        OnServerDataIn(handle, message, "127.0.0.1", serverPort)
      end
    elseif kind == "DISCONNECT" then
      local handle = tonumber(rest)
      buffers[handle] = nil
      OnServerConnectionStatusChanged(handle, serverPort, "OFFLINE")
    elseif kind == "FIRE" then
      local t = timers[rest]
      if t then
        if t.repeating then emit("TIMER " .. rest .. " " .. math.max(1, math.floor(t.ms))) else timers[rest] = nil end
        t.fn(t.obj)
      end
    elseif kind == "CONSOLE" then
      console(rest)
    end
  end)
  if not ok then emit("LOG emulator error: " .. tostring(err)) end
end
