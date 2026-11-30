-- offline: run the Hellraiser learner on recorded frame dumps
local dir = arg[1]
package.path = dir .. "/?.lua;" .. package.path
local learn = dofile(dir .. "/hellraiser/reload_learn.lua")
-- minimal JSON decoder
local function decode(s)
  local i = 1
  local function ws() i = s:find("[^ \t\r\n]", i) or #s + 1 end
  local val
  local function str()
    local j = i + 1 local out = {}
    while true do
      local c = s:sub(j, j)
      if c == '"' then i = j + 1 return table.concat(out) end
      if c == "\\" then local e = s:sub(j + 1, j + 1) out[#out + 1] = ({ n = "\n", t = "\t" })[e] or e j = j + 2
      else out[#out + 1] = c j = j + 1 end
    end
  end
  function val()
    ws() local c = s:sub(i, i)
    if c == "{" then i = i + 1 local t = {} ws()
      if s:sub(i, i) == "}" then i = i + 1 return t end
      while true do ws() local k = str() ws() i = i + 1 t[k] = val() ws() local d = s:sub(i, i) i = i + 1 if d == "}" then return t end end
    elseif c == "[" then i = i + 1 local t = {} ws()
      if s:sub(i, i) == "]" then i = i + 1 return t end
      while true do t[#t + 1] = val() ws() local d = s:sub(i, i) i = i + 1 if d == "]" then return t end end
    elseif c == '"' then return str()
    elseif s:sub(i, i + 3) == "true" then i = i + 4 return true
    elseif s:sub(i, i + 4) == "false" then i = i + 5 return false
    elseif s:sub(i, i + 3) == "null" then i = i + 4 return nil
    else local num = s:match("^-?[%d%.eE+-]+", i) i = i + #num return tonumber(num) end
  end
  return val()
end
local function fmt(v) return v and string.format("(%.2f,%.2f,%.2f)", v.X, v.Y, v.Z) or "-" end
for k = 2, #arg do
  local d = decode(io.open(arg[k], "rb"):read("a"))
  local bones, byName = {}, {}
  for i, n in ipairs(d.bones) do bones[i] = { name = n, parent = d.parents[i], index = i } byName[n] = bones[i] end
  local hidden = {} for _, n in ipairs(d.hiddenAtEnd or {}) do hidden[n] = true end
  local ctx = { bones = bones, byName = byName, rest = d.rest, frames = d.frames, fingers = d.fingers,
    empty = arg[k]:find("_empty") ~= nil, hasEmpty = true, key = d.key, hiddenAtEnd = hidden, profiles = {},
    info = function(s) print("   [learn] " .. s) end }
  print("== " .. arg[k]:match("[^/]+$"))
  for _, fr in ipairs(ctx.frames) do if fr.section and fr.section:lower():find("loop", 1, true) then ctx.looped = true break end end
  learn.prepare(ctx)
  local res, why = learn.analyze(ctx)
  if res == nil then print("   FAILED: " .. tostring(why)) else
    local it = res.item or {}
    print(string.format("   style %s hand %s item %s grip %s (%s) rest %s seat %s approach %s docked %s",
      tostring(res.style), tostring(res.hand), tostring(it.bone), fmt(it.grip and it.grip.loc), tostring(it.gripSource),
      fmt(it.rest and it.rest.loc), fmt(it.seat and it.seat.loc), fmt(it.approach and it.approach.loc), tostring(it.docked)))
    if res.rack then print(string.format("   rack %s axis %s travel %.2f locked %s %s hand %s grip %s every %s", res.rack.bone, fmt(res.rack.axis), res.rack.travel or 0,
      tostring(res.rack.lockedBack), tostring(res.rack.lockedCm), tostring(res.rack.hand), fmt(res.rack.grip and res.rack.grip.loc), tostring(res.rack.every))) else print("   no rack") end
    for _, m in ipairs(res.mechanisms or {}) do print(string.format("   mech %s %.1f deg %.2f cm opener %s", m.bone, m.maxDeg or 0, m.maxCm or 0, tostring(m.opener))) end
    print("   ammo " .. table.concat(res.ammo or {}, ","), "ejected", table.concat(res.ejected or {}, ","))
  end
end
