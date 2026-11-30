local dir, out = arg[1], arg[2]
local learn = dofile(dir .. "/hellraiser/reload_learn.lua")
local src = io.open(arg[0]:gsub("relearn%.lua$", "run.lua"), "rb"):read("a")
-- reuse the decoder from run.lua
local decode = load(src:match("(local function decode.-\nend)\n") .. "\nreturn decode")()
local function enc(v, ind)
  local t = type(v)
  if t == "table" then
    local n = #v
    local isArr = n > 0 or next(v) == nil
    if isArr then for k in pairs(v) do if type(k) ~= "number" then isArr = false break end end end
    local parts = {}
    if isArr then
      for i = 1, n do parts[#parts + 1] = enc(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    for _, k in ipairs(keys) do
      local val = v[k] if val == nil then val = v[tonumber(k)] end
      parts[#parts + 1] = string.format("%q", k) .. ":" .. enc(val)
    end
    return "{" .. table.concat(parts, ",") .. "}"
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "0" end
    if math.type(v) == "integer" then return tostring(v) end
    return string.format("%.9g", v)
  elseif t == "string" then return string.format("%q", v):gsub("\\n", "\n")
  elseif t == "boolean" then return tostring(v) end
  return "null"
end
local old = decode(io.open(out, "rb"):read("a")) or {}
local profiles = {}
for k = 3, #arg do
  local d = decode(io.open(arg[k], "rb"):read("a"))
  local bones, byName = {}, {}
  for i, n in ipairs(d.bones) do bones[i] = { name = n, parent = d.parents[i], index = i } byName[n] = bones[i] end
  local hidden = {} for _, n in ipairs(d.hiddenAtEnd or {}) do hidden[n] = true end
  local ctx = { bones = bones, byName = byName, rest = d.rest, frames = d.frames, fingers = d.fingers,
    empty = arg[k]:find("_empty") ~= nil, hasEmpty = true, key = d.key, hiddenAtEnd = hidden, profiles = profiles,
    info = function(s) end }
  for _, fr in ipairs(ctx.frames) do if fr.section and fr.section:lower():find("loop", 1, true) then ctx.looped = true break end end
  learn.prepare(ctx)
  local res, why = learn.analyze(ctx)
  assert(res, "learn failed " .. arg[k] .. ": " .. tostring(why))
  local o = old[d.key] or {}
  local p = profiles[d.key] or { recorded = {}, name = o.name or d.gun, mesh = o.mesh, poolSize = o.poolSize, hasEmptyReload = true }
  learn.merge(p, res, os.time())
  profiles[d.key] = p
  print(d.key, ctx.empty and "empty" or "tactical", "-> hand", p.hand, "rack", p.rack and p.rack.bone or "-")
end
-- keep any other profiles (none expected)
for k, v in pairs(old) do if profiles[k] == nil then profiles[k] = v print("kept", k) end end
local f = io.open(out, "wb") f:write(enc(profiles)) f:close()
print("written", out)
