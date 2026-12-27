-- Needs tests/mock_server.py running: python3 tests/mock_server.py 8765 &
-- Run from the repo root: lua tests/test_client.lua
package.path = "src/?.lua;" .. package.path
local btm = require("best_tempmail")
local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local cjson = require("cjson")

local MOCK = os.getenv("BTM_MOCK_URL") or "http://127.0.0.1:8765"
local ADDR = "nepu+signup@linsal.site"
local KEY = "test-key-0000"

local function mock(method, path, body)
  local out = {}
  http.request{ url = MOCK .. path, method = method, sink = ltn12.sink.table(out),
    source = body and ltn12.source.string(body) or nil,
    headers = body and { ["content-type"] = "application/json", ["content-length"] = tostring(#body) } or nil }
  return table.concat(out)
end
local function reset(routes) mock("POST", "/__mock/reset", cjson.encode({ routes = routes })) end
local function requests() return cjson.decode(mock("GET", "/__mock/requests")) end
local function waited()
  local n = 0
  for _, r in ipairs(requests()) do if r.path:match("/wait$") then n = n + 1 end end
  return n
end
local function route(m, suffix, ...) return { method = m, path_suffix = suffix, responses = { ... } } end
local function js(status, body, headers) return { status = status, json = body, headers = headers } end
local function txt(status, t, headers) return { status = status, text = t, headers = headers } end

local summary = { id = "m1", from = "Shop <no@shop.com>", subject = "Your code",
  date = "2026-12-27T10:00:00.000Z", has_attachments = false, to = ADDR }
local function listing(...)
  local msgs = { ... }
  return js(200, { messages = setmetatable(msgs, cjson.array_mt), has_more = false, scanned = #msgs,
                   scan_limit_reached = false })
end

local c = btm.new{ api_key = KEY, base_url = MOCK .. "/v1" }

-- ----------------------------------------------------------- tiny runner
local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("  ok    " .. name)
  else failed = failed + 1; print("  FAIL  " .. name .. "\n        " .. tostring(err)) end
end
local function eq(a, b, what)
  if a ~= b then error((what or "value") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end
local function raises(kind, fn)
  local ok, e = pcall(fn)
  if ok then error("expected " .. kind .. ", nothing was raised", 2) end
  if kind == "plain" then
    if btm.is_error(e) then error("expected a plain error, got " .. e.kind, 2) end
  elseif not btm.is_error(e, kind) then
    error("expected " .. kind .. ", got " .. tostring(e), 2)
  end
  return e
end

-- ----------------------------------------------------------------- tests
test("create_inbox sends no body when nothing is set, only set fields otherwise", function()
  reset{ route("POST", "/inboxes", js(201, { address = "a@b.site" })) }
  eq(c:create_inbox().address, "a@b.site")
  c:create_inbox{ domain = "linsal.site", lifetime_minutes = 60 }
  local r = requests()
  eq(r[1].body, "", "first body")
  local b = cjson.decode(r[2].body)
  eq(b.domain, "linsal.site"); eq(b.lifetime_minutes, 60); eq(b.username, nil)
end)

test("plus-addressed address survives the path", function()
  reset{ route("GET", "", js(200, { address = ADDR })) }
  c:get_inbox(ADDR)
  eq(requests()[1].raw_path, "/v1/inboxes/nepu%2Bsignup%40linsal.site")
end)

test("delete: 404 is success, 500 is not", function()
  reset{ route("DELETE", "", js(404, { error = "gone" })) }
  c:delete_inbox(ADDR)
  reset{ route("DELETE", "", js(500, { error = "boom" })) }
  raises("ApiError", function() c:delete_inbox(ADDR) end)
end)

test("list sends every filter and nothing else", function()
  reset{ route("GET", "/messages", listing()) }
  local want = { limit = "20", offset = "40", order = "oldest", from = "github", subject = "verify",
    q = "confirm", to = "+signup", body = "click", exclude_from = "news", exclude_subject = "welcome",
    attachment_name = "invoice", attachment_type = "pdf", has_attachments = "false", has_code = "true",
    has_link = "false", since = "2026-12-27T10:00:00Z", ["until"] = "2026-12-28T00:00:00Z" }
  c:list_messages(ADDR, { limit = 20, offset = 40, order = "oldest", from = "github", subject = "verify",
    q = "confirm", to = "+signup", body = "click", exclude_from = "news", exclude_subject = "welcome",
    attachment_name = "invoice", attachment_type = "pdf", has_attachments = false, has_code = true,
    has_link = false, since = "2026-12-27T10:00:00Z", ["until"] = "2026-12-28T00:00:00Z" })
  local got = requests()[1].query
  for k, v in pairs(want) do eq(got[k], v, k) end
  for k in pairs(got) do if want[k] == nil then error("unexpected parameter " .. k) end end
  raises("plain", function() c:list_messages(ADDR, { frmo = "typo" }) end)
  raises("plain", function() c:list_messages(ADDR, { limit = 0 }) end)
  raises("plain", function() c:list_messages(ADDR, { has_code = "yes" }) end)
end)

test("get_message reads the nested message and attachment shape", function()
  reset{ route("GET", "/m1", js(200, { success = true, message = { id = "m1", text = "hi",
    attachments = { { index = 0, filename = "a.pdf", mime = "application/pdf", size = 1234,
                      downloadable = false, requires_plan = "pro" } } } })) }
  local m = c:get_message(ADDR, "m1")
  eq(m.text, "hi"); eq(m.attachments[1].mime, "application/pdf")
end)

local function refuse(...)
  reset{ route("GET", "/wait", txt(500, "this mock refuses the long poll")),
         route("GET", "/otp", js(200, { message_id = "m1", code = "482913", confidence = "high" })),
         route("GET", "/messages", listing(...)) }
end

test("guard: the mock really refuses the long poll", function()
  refuse()
  raises("ApiError", function() c:wait_for_message(ADDR, 1) end)
end)

test("wait_for_message finds mail that had already arrived", function()
  refuse(summary)
  eq(c:wait_for_message(ADDR, 5).id, "m1"); eq(waited(), 0, "/wait calls")
end)

test("wait_for_code finds mail that had already arrived", function()
  refuse(summary)
  eq(c:wait_for_code(ADDR, 5), "482913"); eq(waited(), 0, "/wait calls")
end)

test("unfiltered wait long-polls when the inbox is empty", function()
  reset{ route("GET", "/wait", js(200, { message = summary })), route("GET", "/messages", listing()) }
  eq(c:wait_for_message(ADDR, 5).id, "m1")
  local n = 0
  for _, r in ipairs(requests()) do
    if r.path:match("/wait$") then n = n + 1; eq(r.query.timeout, "5", "timeout") end
  end
  eq(n, 1, "/wait calls")
end)

test("filtered wait never long-polls", function()
  reset{ route("GET", "/wait", txt(500, "no")), route("GET", "/messages", listing(), listing(summary)) }
  eq(c:wait_for_message(ADDR, 10, { subject = "code", has_code = true }).id, "m1")
  local r = requests()
  local last = r[#r]
  eq(last.query.subject, "code"); eq(last.query.has_code, "true"); eq(last.query.limit, "1")
  eq(waited(), 0, "/wait calls")
end)

test("honours the timeout across several long polls", function()
  reset{ route("GET", "/wait", js(200, { message = cjson.null, timed_out = true })),
         route("GET", "/messages", listing()) }
  local t = socket.gettime()
  raises("NoMessageError", function() c:wait_for_message(ADDR, 2.5) end)
  if socket.gettime() - t < 2.4 then error("gave up early") end
  if waited() < 2 then error("expected more than one long poll") end
end)

test("a short 429 during a wait pauses and keeps waiting; a long one raises", function()
  reset{ route("GET", "/wait", js(429, { error = "Too many concurrent wait requests." }, { ["Retry-After"] = "1" }),
                               js(200, { message = summary })),
         route("GET", "/messages", listing()) }
  local t = socket.gettime()
  eq(c:wait_for_message(ADDR, 10).id, "m1")
  if socket.gettime() - t < 0.9 then error("did not pause") end
  eq(waited(), 2, "/wait calls")
  reset{ route("GET", "/wait", js(429, { error = "Daily limit reached." }, { ["Retry-After"] = "3600" })),
         route("GET", "/messages", listing()) }
  t = socket.gettime()
  local e = raises("ApiError", function() c:wait_for_message(ADDR, 10) end)
  eq(e.status, 429)
  if socket.gettime() - t >= 2 then error("should not have waited") end
end)

test("wait_for_code raises when no code could be extracted", function()
  reset{ route("GET", "/otp", js(200, { message_id = "m1", code = cjson.null, confidence = "none" })),
         route("GET", "/messages", listing(summary)) }
  local e = raises("ExtractionError", function() c:wait_for_code(ADDR, 2) end)
  eq(e.message_id, "m1")
end)

test("API error carries status, message, request id and retry-after", function()
  reset{ route("GET", "/usage", js(429, { error = "Slow down.", request_id = "req_1" }, { ["Retry-After"] = "30" })) }
  local e = raises("ApiError", function() c:get_usage() end)
  eq(e.status, 429); eq(e.retry_after, 30); eq(e.request_id, "req_1")
  assert(tostring(e):find("429: Slow down.", 1, true), tostring(e))
  reset{ route("GET", "/health", txt(502, "<html>Bad Gateway</html>", { ["X-Request-ID"] = "edge-9" })) }
  e = raises("ApiError", function() c:get_health() end)
  assert(tostring(e):find("Bad Gateway", 1, true)); eq(e.request_id, "edge-9")
end)

test("sends the key, keyless sends none, the key is never printable", function()
  reset{ route("GET", "/usage", js(200, { plan = "free" })) }
  c:get_usage()
  btm.new{ base_url = MOCK .. "/v1" }:get_usage()
  local r = requests()
  eq(r[1].headers["x-api-key"], KEY); eq(r[2].headers["x-api-key"], nil)
  assert(r[1].headers["user-agent"]:find("^best%-tempmail%-lua/"))
  assert(not tostring(c):find(KEY, 1, true))
end)

test("verifies webhook signatures", function()
  local body = '{"event":"message.received","timestamp":1766829600,"address":"a@b.site","message":{"id":"m1","subject":"Hi"}}'
  local sig = "v1,EQb7/NtzC0YwoxYyuSJqowVb4/YJYDvErWCVykNThJM="
  eq(btm.verify_webhook("whsec_test", "1766829600", sig, body, 0).message.subject, "Hi")
  raises("InvalidSignatureError", function() btm.verify_webhook("whsec_test", "1766829600", sig, (body:gsub("Hi", "Ho")), 0) end)
  raises("InvalidSignatureError", function() btm.verify_webhook("whsec_test", "1766829600", sig, body) end)
  raises("InvalidSignatureError", function() btm.verify_webhook("other", "1766829600", sig, body, 0) end)
end)

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
