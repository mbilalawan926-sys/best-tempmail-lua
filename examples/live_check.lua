-- Checks this package against the real API. Needs BTM_API_KEY. Exits 1 on any failure.
--   lua examples/live_check.lua
package.path = "src/?.lua;" .. package.path
local btm = require("best_tempmail")
local socket = require("socket")

local key = os.getenv("BTM_API_KEY")
if not key or key == "" then
  io.stderr:write("BTM_API_KEY is not set; refusing to run a live check that would test nothing.\n")
  os.exit(1)
end
local c = btm.new{ api_key = key }
local fails = 0
local function check(name, fn)
  local ok, detail = pcall(fn)
  if ok then print("PASS  " .. name .. (detail and ("  (" .. detail .. ")") or ""))
  else fails = fails + 1; print("FAIL  " .. name .. ": " .. tostring(detail)) end
end

check("usage", function() return "plan " .. tostring(c:get_usage().plan) end)
check("key not printable", function() assert(not tostring(c):find(key, 1, true), "leaked") end)
local addr = c:create_inbox().address
check("create inbox", function() return addr end)
check("domains", function() assert(#c:get_domains() > 0, "empty") end)
check("every filter accepted", function()
  c:list_messages(addr, { from = "a", to = "+x", has_code = true, order = "oldest", limit = 5 })
end)
check("filtered wait times out", function()
  local ok, e = pcall(c.wait_for_message, c, addr, 3, { subject = "never" })
  assert(not ok and btm.is_error(e, "NoMessageError"), "no timeout: " .. tostring(e))
end)
check("unfiltered wait honours 60s", function()
  local t = socket.gettime()
  local ok, e = pcall(c.wait_for_message, c, addr, 60)
  assert(not ok and btm.is_error(e, "NoMessageError"), tostring(e))
  local s = socket.gettime() - t
  assert(s >= 59, "gave up early")
  return string.format("waited %.0fs", s)
end)
check("delete", function() c:delete_inbox(addr) end)
check("delete again", function() c:delete_inbox(addr) end)
print(fails > 0 and ("\n" .. fails .. " FAILED") or "\nALL PASSED")
os.exit(fails > 0 and 1 or 0)
