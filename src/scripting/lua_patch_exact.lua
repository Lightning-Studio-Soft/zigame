-- zigame's Lua patch keeps the count hook inside Lua's instruction loop
-- (vendor/lua/PORTING.md). This script records every count-hook firing — the
-- line of the instruction it fired on — under several intervals and kinds of
-- code, and returns the record as text. Stock Lua 5.4.8 and the patched Lua
-- must return the same text, byte for byte: `lua_patch_tests.zig` pins its
-- SHA-256, taken from stock Lua with
--
--   lua -e 'io.write(dofile("lua_patch_exact.lua"))' | sha256sum
--
-- Uses only the base, coroutine, debug, math, string and table libraries.
local out = {}
local function record(tag)
  return function()
    local info = debug.getinfo(2, "Sl")
    out[#out + 1] = tag .. info.short_src .. ":" .. info.currentline
  end
end

-- A little of everything the VM does: loops, varargs, metamethods, errors
-- caught by pcall, C calling Lua (sort, gsub), coroutines, tail calls, goto,
-- generic for and a to-be-closed variable.
local function work()
  local t = {}
  for i = 1, 30 do t[i] = i * 2 end
  local function va(...) local n = select("#", ...); return n, ... end
  local s = 0
  for i = 1, 10 do local n = va(i, i + 1, i + 2); s = s + n end
  local mt = { __index = function(_, k) return k * 3 end, __add = function() return 7 end }
  local p = setmetatable({}, mt)
  s = s + p[5] + (p + p)
  pcall(function() error("boom") end)
  pcall(function(...) local x = nil; return x.y end, 1, 2)
  table.sort(t, function(a, b) return a > b end)
  string.gsub("abcabc", "b", function(c) return c:upper() end)
  local co = coroutine.wrap(function(a, ...)
    local x = a
    for _ = 1, 5 do x = x + coroutine.yield(x) end
    return x
  end)
  co(1); co(2); co(3)
  local function tail(n) if n == 0 then return 0 end return tail(n - 1) end
  tail(20)
  for _, v in pairs({ a = 1, b = 2, c = 3 }) do s = s + v end
  local i = 0
  ::top:: i = i + 1; if i < 5 then goto top end
  local tbc <close> = setmetatable({}, { __close = function() s = s + 1 end })
  return s
end

for _, n in ipairs({ 1, 2, 3, 7, 50, 10000 }) do
  out[#out + 1] = "interval " .. n
  debug.sethook(record("h" .. n .. " "), "", n)
  work()
  debug.sethook()
  -- A coroutine with a hook of its own.
  local co = coroutine.create(function()
    local s = 0
    for i = 1, 20 do s = s + i; if i % 5 == 0 then coroutine.yield(s) end end
    return s
  end)
  debug.sethook(co, record("c" .. n .. " "), "", n)
  while coroutine.status(co) ~= "dead" do coroutine.resume(co) end
end

-- Errors raised from inside the hook, some caught by pcall.
local fires = 0
local results = {}
local outer_ok, outer_e = pcall(function()
  debug.sethook(function()
    fires = fires + 1
    if fires % 10 == 9 then error("budget " .. fires, 1) end
  end, "", 4)
  for _ = 1, 6 do
    local ok, e = pcall(function() local x = 0; for i = 1, 40 do x = x + i end; return x end)
    results[#results + 1] = tostring(ok) .. " " .. tostring(e)
  end
end)
debug.sethook()
out[#out + 1] = "fires " .. fires .. " " .. tostring(outer_ok) .. " " .. tostring(outer_e)
  .. " " .. table.concat(results, " | ")

-- The instruction budget the way zigame's runtime keeps it (runtime.zig,
-- `instructionHook`): each firing adds the interval; past the limit the hook
-- runs on every instruction and raises, so a pcall buys one instruction.
for _, cfg in ipairs({ { 1, 1000 }, { 10, 1000 }, { 7, 333 }, { 10000, 50000 }, { 3, 500 } }) do
  local step, limit = cfg[1], cfg[2]
  local total, lines = 0, {}
  local function budget()
    local _, _, count = debug.gethook()
    total = total + count
    if total <= limit then return end
    debug.sethook(budget, "", 1)
    lines[#lines + 1] = debug.getinfo(2, "l").currentline
    error("script exceeded " .. limit .. " instructions in one tick")
  end
  local co = coroutine.create(function()
    debug.sethook(budget, "", step)
    local function spin(...)
      local s = 0
      for i = 1, 100000 do
        s = s + i
        if i % 100 == 0 then pcall(function(...) return select("#", ...) end, 1, 2) end
      end
      return s
    end
    for _ = 1, 50 do pcall(spin, 1, 2, 3) end
  end)
  local ok, e = coroutine.resume(co)
  out[#out + 1] = table.concat({ step, limit, tostring(ok), e, total, table.concat(lines, ",") }, " ")
end

return #out .. " lines\n" .. table.concat(out, "\n") .. "\n"
