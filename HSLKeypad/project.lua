-- HSL Keypad agent: project discovery beyond lights and fans —
-- rooms, Advanced Lighting scenes, macros, and each room's Watch / Listen
-- sources. Pure parsing + probing; driver.lua wires the results in.
--
-- What's documented (snap-one.github.io DriverWorks docs):
--   * Scene commands ACTIVATE_SCENE / DEACTIVATE_SCENE / TOGGLE_SCENE {SCENE_ID}
--     and scene events (Activated = id*5, Deactivated = id*5+1)
--   * Room commands SELECT_VIDEO_DEVICE / SELECT_AUDIO_DEVICE {deviceid} and
--     room variables 1001 (current audio device) / 1002 (current video device)
--   * C4:SendUIRequest(id, request, params) -> XML reply, C4:GetProjectItems
-- What isn't (so these are probed, and every probe is logged by
-- "Log Project Info"): the request names that list scenes, macros and room
-- sources, the macro run command, and the project XML schema.

local Project = {}

-- XML ------------------------------------------------------------------------------

local function unescape(s)
  return (s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&"))
end
Project.unescape = unescape

--- Control4's yes: "1", "True", "on"…
function Project.truthy(value)
  local v = tostring(value or ""):lower()
  return v == "1" or v == "true" or v == "on"
end

local function field(block, ...)
  for _, tag in ipairs({ ... }) do
    local v = block:match("<" .. tag .. "[^>]*>(.-)</" .. tag .. ">")
    if v then return unescape(v) end
    v = block:match("%s" .. tag .. '="([^"]*)"')
    if v then return unescape(v) end
  end
end

--- Project items: every <item> header (id, name, type) in GetProjectItems XML,
--- in document order, with the text up to the next item as `data`.
function Project.items(xml)
  local out = {}
  if type(xml) ~= "string" then return out end
  local pos = 1
  while true do
    local s, e, id, name, kind = xml:find("<item>%s*<id>(%d+)</id>%s*<name>(.-)</name>%s*<type>(%d+)</type>", pos)
    if not s then break end
    local nextItem = xml:find("<item>", e + 1, true) or #xml + 1
    out[#out + 1] = { id = tonumber(id), name = unescape(name), type = tonumber(kind), data = xml:sub(e + 1, nextItem - 1) }
    pos = e + 1
  end
  return out
end

--- Records with an id and a name in any reply XML: <scene><id>3</id><name>…
--- or <macro id="7" name="…"/> and similar. Deduplicated by id.
function Project.records(xml, tags)
  local out, seen = {}, {}
  if type(xml) ~= "string" then return out end
  for _, tag in ipairs(tags or { "scene_info", "scene", "macro", "device", "source", "item", "entry" }) do
    for block in xml:gmatch("<" .. tag .. "[%s>].-</" .. tag .. ">") do
      local id = tonumber(field(block, "id", "scene_id", "sceneid", "SCENE_ID", "macro_id", "deviceid", "device_id"))
      local name = field(block, "name", "scene_name", "NAME", "display_name")
      if id and name and not seen[id] then
        seen[id] = true
        local active = field(block, "is_active")
        if active then active = active:lower() == "true" end
        out[#out + 1] = { id = id, name = name, active = active }
      end
    end
    for attrs in xml:gmatch("<" .. tag .. "(%s[^>]-)/?>") do
      local id = tonumber(attrs:match('%sid="(%d+)"'))
      local name = attrs:match('%sname="([^"]*)"')
      if id and name and not seen[id] then seen[id] = true; out[#out + 1] = { id = id, name = unescape(name) } end
    end
  end
  return out
end

-- Discovery --------------------------------------------------------------------------

Project.ROOM_TYPE = 8
Project.AL_FILES = { "control4_agent_adv_lighting.c4i", "control4_agent_advanced_lighting.c4i", "advanced_lighting.c4i" }
Project.MACRO_FILES = { "control4_agent_macros.c4i", "macros.c4i" }
Project.SCENE_REQUESTS = { "GET_SCENE_LIST", "GET_SCENES", "GET_ALL_SCENES" }  -- X4: GET_SCENE_LIST
Project.MACRO_REQUESTS = { "GET_MACROS", "GET_ALL_MACROS", "GET_MACRO_LIST" }  -- X4: GET_MACROS
Project.ROOM_AUDIO_VAR, Project.ROOM_VIDEO_VAR = 1001, 1002

--- Finds an agent's device ID by its driver file, then by name in the
--- project's AGENTS items.
function Project.findAgent(c4, files, namePattern, agentItems)
  for _, file in ipairs(files) do
    local ok, ids = c4("GetDevicesByC4iName", file)
    if ok and type(ids) == "table" then
      -- Either a list of IDs or a map of ID -> name; accept both.
      for k, v in pairs(ids) do return tonumber(type(v) == "number" and v or k) end
    end
  end
  for _, item in ipairs(agentItems or {}) do
    if item.name:lower():find(namePattern) then return item.id end
  end
end

--- Tries each request in turn; returns the first non-empty list of records,
--- plus a log of what each request returned.
function Project.probe(c4, deviceId, requests, tags)
  local log = {}
  if not deviceId then return {}, log end
  for _, request in ipairs(requests) do
    local ok, reply = c4("SendUIRequest", deviceId, request, {})
    log[#log + 1] = { request = request, reply = ok and reply or nil }
    if ok and type(reply) == "string" then
      local found = Project.records(reply, tags)
      if #found > 0 then return found, log, request end
    end
  end
  return {}, log
end

--- One agent's scenes or macros: what it answers to the first request that
--- works, else what its project item data holds. `agentItems` is a function, so
--- the project's agents are only read when that's needed. Returns the records,
--- the log of requests, which source worked, and whether there was any answer
--- at all (an empty list isn't the same as no reply).
function Project.agentList(c4, agentId, requests, tags, itemTags, agentItems)
  local found, log, request = Project.probe(c4, agentId, requests, tags)
  if #found == 0 and agentId then
    found = Project.fromItemData(agentItems(), agentId, itemTags)
    if #found > 0 then request = "project item data" end
  end
  local answered = #found > 0
  for _, entry in ipairs(log) do answered = answered or type(entry.reply) == "string" end
  return found, log, request, answered
end

--- true if `records` ({id, name} list) and `known` (id -> { name }) hold the
--- same ids and names.
function Project.sameRecords(records, known)
  local count = 0
  for _ in pairs(known) do count = count + 1 end
  if #records ~= count then return false end
  for _, r in ipairs(records) do
    if not known[r.id] or known[r.id].name ~= r.name then return false end
  end
  return true
end

--- Records (id + name) stored in one project item's own data, e.g. scenes
--- kept in the Advanced Lighting agent's item data.
function Project.fromItemData(items, itemId, tags)
  for _, item in ipairs(items or {}) do
    if item.id == itemId then return Project.records(item.data, tags) end
  end
  return {}
end

--- The sources a room shows in Navigator, in Navigator's order. Room project
--- data (escaped XML in the item's <state>) lists every device under
--- <OrderedWatchList> / <OrderedListenList> as
--- <device><deviceid>N</deviceid><order>K</order><hidden>0|1</hidden></device>;
--- the visible ones (hidden 0) are the room's Watch / Listen sources.
--- Device IDs near 2^32 are Navigator's built-in entries, not devices.
--- Rooms hidden in Navigator (<RoomHidden>True) publish no sources.
Project.WATCH_LIST, Project.LISTEN_LIST = "OrderedWatchList", "OrderedListenList"
function Project.roomHidden(roomData)
  local v = unescape(roomData or ""):match("<RoomHidden>(%w+)</RoomHidden>")
  return v ~= nil and (v:lower() == "true" or v == "1")
end
function Project.orderedSources(roomData, listTag)
  local state = unescape(roomData or "")
  if Project.roomHidden(state) then return {} end
  local inner = state:match("<" .. listTag .. ">(.-)</" .. listTag .. ">")
  local out = {}
  if not inner then return out end
  for block in inner:gmatch("<device>(.-)</device>") do
    local id = tonumber(block:match("<deviceid>(%d+)</deviceid>"))
    local hidden = block:match("<hidden>(%w+)</hidden>")
    local order = tonumber(block:match("<order>(%d+)</order>")) or math.huge
    if id and id < 100000 and hidden ~= "1" and hidden ~= "True" then
      out[#out + 1] = { id = id, order = order, seq = #out }
    end
  end
  table.sort(out, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    return a.seq < b.seq
  end)
  local ids = {}
  for i, s in ipairs(out) do ids[i] = s.id end
  return ids
end

--- A source's catalog ID: stable, unique per room + device.
function Project.sourceId(room, device) return room * 100000 + device end
function Project.splitSourceId(id) return math.floor(id / 100000), id % 100000 end

--- The state of the Digital Media queue a room is in ("Play", "Pause"…), from
--- <queues><queue><state>Play</state><rooms><id>12</id>…</rooms></queue></queues>;
--- nil if the room isn't in one.
function Project.queueState(xml, roomId)
  if type(xml) ~= "string" then return nil end
  if not xml:find("<queue", 1, true) then xml = unescape(xml) end
  for block in xml:gmatch("<queue[%s>].-</queue>") do
    for id in (block:match("<rooms>(.-)</rooms>") or ""):gmatch("<id>%s*(%d+)%s*</id>") do
      if tonumber(id) == roomId then return block:match("<state>%s*(.-)%s*</state>") end
    end
  end
end

--- A fan proxy's GET_SETUP reply → speed count (default 3), speed names
--- (only when there's one per speed), and whether the fan really gave a count.
function Project.fanSetup(xml)
  if type(xml) ~= "string" then return 3, nil, false end
  local count = tonumber(field(xml, "speeds_count", "speed_count", "discrete_levels") or "")
  local known = count ~= nil and count >= 1 and count <= 10
  if not known then count = 3 end
  local names = {}
  for name in (field(xml, "speed_names") or ""):gmatch("[^,]+") do
    name = name:match("^%s*(.-)%s*$")
    if name ~= "" then names[#names + 1] = name end
  end
  if #names ~= count then names = nil end
  return count, names, known
end

return Project
