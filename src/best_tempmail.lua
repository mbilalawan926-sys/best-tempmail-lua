--- Disposable email inboxes for automated tests.
-- Lua 5.3+, LuaSocket, LuaSec (https) and lua-cjson.
--
--   local btm = require("best_tempmail")
--   local client = btm.new{ api_key = os.getenv("BTM_API_KEY") }
--   local inbox = client:create_inbox()
--   sign_up(inbox.address)
--   local code = client:wait_for_code(inbox.address, 60, { subject = "verify" })
--   client:delete_inbox(inbox.address)

local http = require("socket.http")
local socket = require("socket")
local ltn12 = require("ltn12")
local cjson = require("cjson.safe")

local M = {
  VERSION = "1.0.0",
  DEFAULT_BASE_URL = "https://api.best-tempmail.com/v1",
}

local MAX_SERVER_WAIT = 50
local POLL_INTERVAL = 2
local DEFAULT_BACKOFF = 5  -- seconds, when a 429 inside a wait gives no Retry-After
local MAX_BACKOFF = 30     -- a longer Retry-After is a real limit: raise it

local FILTERS = { "from", "subject", "q", "to", "body", "exclude_from", "exclude_subject",
  "attachment_name", "attachment_type", "has_attachments", "has_code", "has_link", "since", "until" }
local PAGING = { "limit", "offset", "order" }
local BOOLEANS = { has_attachments = true, has_code = true, has_link = true }

-- ------------------------------------------------------------------ errors
-- Every error is a table with a `kind` and a readable tostring(), raised with
-- error(e, 0). Check it with btm.is_error(e, "ApiError").

local Error = {}
Error.__index = Error
Error.__tostring = function(e) return e.message end

local function raise(kind, message, fields)
  local e = setmetatable(fields or {}, Error)
  e.kind, e.message = kind, message
  error(e, 0)
end

--- True when e is one of this library's errors (of the given kind, if any).
function M.is_error(e, kind)
  return getmetatable(e) == Error and (kind == nil or e.kind == kind)
end

-- ------------------------------------------------------------------ helpers

--- Percent-encodes all but unreserved characters, so @ and + survive a path.
function M.escape(value)
  return (tostring(value):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function str(t, k)
  if type(t) == "table" and type(t[k]) == "string" then return t[k] end
  return nil
end

local function now() return socket.gettime() end

-- ------------------------------------------------------------------ client

local Client = {}
Client.__index = Client
Client.__tostring = function(c)
  -- Never contains the key: test output and CI logs are not private.
  return "best_tempmail.Client(" .. c.base_url .. ", key=" .. (c._key and "set" or "none") .. ")"
end

--- Creates a client. opts: api_key, base_url, timeout (one HTTP request, in
-- seconds; keep it above 55, the longest a long poll holds the connection).
function M.new(opts)
  opts = opts or {}
  local key = opts.api_key
  if key == "" then key = nil end
  return setmetatable({
    _key = key,
    base_url = (opts.base_url or M.DEFAULT_BASE_URL):gsub("/+$", ""),
    timeout = opts.timeout or 90,
  }, Client)
end

--- The plain HTTP layer. Returns the raw body and the (lowercased) headers.
-- Raises ApiError for any non-2xx answer.
function Client:request(method, path, query, body)
  local url = self.base_url .. path
  if query and #query > 0 then
    local parts = {}
    for _, kv in ipairs(query) do parts[#parts + 1] = M.escape(kv[1]) .. "=" .. M.escape(kv[2]) end
    url = url .. "?" .. table.concat(parts, "&")
  end
  local headers = { ["accept"] = "application/json", ["user-agent"] = "best-tempmail-lua/" .. M.VERSION }
  if self._key then headers["x-api-key"] = self._key end
  local payload
  if body ~= nil then
    payload = cjson.encode(body)
    headers["content-type"] = "application/json"
    headers["content-length"] = tostring(#payload)
  elseif method == "POST" then
    headers["content-length"] = "0"
  end

  local transport = http
  if url:sub(1, 8) == "https://" then transport = require("ssl.https") end
  transport.TIMEOUT = self.timeout
  local chunks = {}
  local ok, code, rh = transport.request{
    url = url, method = method, headers = headers,
    source = payload and ltn12.source.string(payload) or nil,
    sink = ltn12.sink.table(chunks), redirect = false,
  }
  if not ok then
    raise("TransportError", "best-tempmail: " .. method .. " " .. path .. ": " .. tostring(code))
  end
  local raw = table.concat(chunks)
  rh = rh or {}
  if type(code) ~= "number" or code < 200 or code > 299 then
    local p = cjson.decode(raw)
    if type(p) ~= "table" then p = nil end
    local msg = str(p, "error") or str(p, "message")
    if not msg then
      msg = raw:match("^%s*(.-)%s*$")
      if #msg > 200 then msg = msg:sub(1, 200) .. "..." end
    end
    local rid = str(p, "request_id") or rh["x-request-id"]
    local retry = tonumber(rh["retry-after"] or "")
    local upgrade = str(p, "upgrade")
    local text = "best-tempmail: " .. tostring(code)
    if msg ~= "" then text = text .. ": " .. msg end
    if retry then text = text .. " (retry after " .. retry .. "s)" end
    if upgrade then text = text .. " (see " .. upgrade .. ")" end
    if rid then text = text .. " [request " .. rid .. "]" end
    raise("ApiError", text, { status = code, server_message = msg, request_id = rid,
                              retry_after = retry, upgrade = upgrade })
  end
  return raw, rh
end

function Client:_call(method, path, query, body)
  local raw = self:request(method, path, query, body)
  if raw:match("^%s*$") then return {} end
  local j = cjson.decode(raw)
  if j == nil then
    raise("TempMailError", "best-tempmail: " .. method .. " " .. path .. " returned something that is not JSON")
  end
  return j
end

-- ----------------------------------------------------------------- inboxes

--- opts: username, domain, lifetime_minutes. Returns the inbox table
-- (address, created_at, expires_at...).
function Client:create_inbox(opts)
  opts = opts or {}
  local body = {}
  local any = false
  for _, k in ipairs({ "username", "domain", "lifetime_minutes" }) do
    if opts[k] ~= nil and opts[k] ~= "" then body[k] = opts[k]; any = true end
  end
  local j = self:_call("POST", "/inboxes", nil, any and body or nil)
  if not str(j, "address") then
    raise("TempMailError", "best-tempmail: inbox created but the response carried no address")
  end
  return j
end

function Client:create_inboxes(count, domain)
  if type(count) ~= "number" or count < 1 or count > 50 then error("count must be between 1 and 50", 2) end
  local body = { count = count }
  if domain and domain ~= "" then body.domain = domain end
  return self:_call("POST", "/inboxes/bulk", nil, body)
end

function Client:get_inbox(address) return self:_call("GET", "/inboxes/" .. M.escape(address)) end

--- Deleting an inbox that is already gone is not an error.
function Client:delete_inbox(address)
  local ok, e = pcall(self._call, self, "DELETE", "/inboxes/" .. M.escape(address))
  if not ok and not (M.is_error(e, "ApiError") and e.status == 404) then error(e, 0) end
end

function Client:get_domains()
  return self:_call("GET", "/domains").domains or {}
end

--- Creates an inbox, calls fn(inbox) and deletes the inbox afterwards, even
-- if fn raised. Returns what fn returned.
function Client:with_inbox(fn, opts)
  local inbox = self:create_inbox(opts)
  local res = table.pack(pcall(fn, inbox))
  pcall(self.delete_inbox, self, inbox.address)
  if not res[1] then error(res[2], 0) end
  return table.unpack(res, 2, res.n)
end

-- ---------------------------------------------------------------- messages

local function build_query(opts, allowed)
  opts = opts or {}
  local known = {}
  for _, k in ipairs(allowed) do known[k] = true end
  for k in pairs(opts) do
    if not known[k] then error("unknown option: " .. tostring(k), 3) end
  end
  local q = {}
  for _, k in ipairs(allowed) do
    local v = opts[k]
    if v ~= nil and v ~= "" then
      if BOOLEANS[k] then
        if v == true or v == "true" then v = "true"
        elseif v == false or v == "false" then v = "false"
        else error(k .. " must be true or false", 3) end
      elseif k == "limit" then
        local n = tonumber(v)
        if not n or n < 1 or n > 200 or n % 1 ~= 0 then error("limit must be between 1 and 200", 3) end
        v = string.format("%d", n)
      elseif k == "offset" then
        local n = tonumber(v)
        if not n or n < 0 or n > 5000 or n % 1 ~= 0 then error("offset must be between 0 and 5000", 3) end
        v = string.format("%d", n)
      elseif k == "order" then
        if v ~= "newest" and v ~= "oldest" then error("order must be newest or oldest", 3) end
      else
        v = tostring(v)
        if #v > 200 then error(k .. " is longer than 200 characters", 3) end
      end
      q[#q + 1] = { k, v }
    end
  end
  return q
end

local LIST_ALLOWED = {}
for _, k in ipairs(PAGING) do LIST_ALLOWED[#LIST_ALLOWED + 1] = k end
for _, k in ipairs(FILTERS) do LIST_ALLOWED[#LIST_ALLOWED + 1] = k end

--- opts: limit offset order from subject q to body exclude_from exclude_subject
-- attachment_name attachment_type has_attachments has_code has_link since until.
-- An unknown option raises, so a typo never quietly matches everything.
function Client:list_messages(address, opts)
  return self:_call("GET", "/inboxes/" .. M.escape(address) .. "/messages", build_query(opts, LIST_ALLOWED))
end

function Client:get_message(address, id)
  return self:_call("GET", "/inboxes/" .. M.escape(address) .. "/messages/" .. M.escape(id)).message
end

function Client:get_otp(address, id)
  return self:_call("GET", "/inboxes/" .. M.escape(address) .. "/messages/" .. M.escape(id) .. "/otp")
end

function Client:get_links(address, id)
  return self:_call("GET", "/inboxes/" .. M.escape(address) .. "/messages/" .. M.escape(id) .. "/links")
end

--- Returns the attachment's bytes as a string.
function Client:download_attachment(address, id, index)
  if type(index) ~= "number" or index < 0 then error("attachment index must not be negative", 2) end
  return (self:request("GET", "/inboxes/" .. M.escape(address) .. "/messages/" .. M.escape(id) ..
                       "/attachments/" .. string.format("%d", index)))
end

-- ------------------------------------------------------------------- waits

local function first_of(listing)
  local msgs = type(listing) == "table" and listing.messages
  if type(msgs) == "table" and type(msgs[1]) == "table" then return msgs[1] end
  return nil
end

--- Waits for a message and returns its summary table.
-- Looks at mail that ALREADY arrived before waiting: the long poll signals
-- mail arriving and cannot see a message that landed before the call. With a
-- filter it polls the listing, because the long poll cannot filter. The
-- timeout (seconds, default 60) is the caller's, across as many requests as
-- it takes.
function Client:wait_for_message(address, timeout, filters)
  timeout = timeout or 60
  local q = build_query(filters, FILTERS)
  local filtered = #q > 0
  q[#q + 1] = { "limit", "1" }
  local path = "/inboxes/" .. M.escape(address)
  local start = now()
  local deadline = start + timeout

  -- A short 429 inside a wait (for example too many waits open on one key)
  -- means "try again in a moment", not "give up". Longer limits still raise.
  -- Returns nil after pausing when the server said it is busy.
  local function attempt(p, query)
    local ok, res = pcall(self._call, self, "GET", p, query)
    if ok then return res end
    local pause = M.is_error(res, "ApiError") and (res.retry_after or DEFAULT_BACKOFF)
    if not pause or res.status ~= 429 or pause > MAX_BACKOFF then error(res, 0) end
    local left = deadline - now()
    if left > 0 then socket.sleep(math.min(left, pause)) end
    return nil
  end

  local m = first_of(attempt(path .. "/messages", q))
  if m then return m end

  while now() < deadline do
    local left = deadline - now()
    if filtered then
      socket.sleep(math.min(left, POLL_INTERVAL))
      m = first_of(attempt(path .. "/messages", q))
      if m then return m end
    else
      local secs = math.max(1, math.min(MAX_SERVER_WAIT, math.ceil(left)))
      local w = attempt(path .. "/wait", { { "timeout", string.format("%d", secs) } })
      if w and w.timed_out ~= true and type(w.message) == "table" then return w.message end
    end
  end
  raise("NoMessageError", string.format("best-tempmail: no matching message arrived at %s within %.1fs",
                                        address, now() - start))
end

function Client:wait_for_otp(address, timeout, filters)
  local m = self:wait_for_message(address, timeout, filters)
  return self:get_otp(address, m.id)
end

--- Raises ExtractionError rather than returning an empty code.
function Client:wait_for_code(address, timeout, filters)
  local r = self:wait_for_otp(address, timeout, filters)
  if str(r, "code") and r.code ~= "" then return r.code end
  raise("ExtractionError", "best-tempmail: message " .. tostring(str(r, "message_id")) ..
        " arrived but no verification code could be extracted from it",
        { message_id = str(r, "message_id"), confidence = str(r, "confidence") })
end

function Client:wait_for_action_url(address, timeout, filters)
  local m = self:wait_for_message(address, timeout, filters)
  local l = self:get_links(address, m.id)
  if str(l, "action_url") and l.action_url ~= "" then return l.action_url end
  raise("ExtractionError", "best-tempmail: message " .. tostring(str(l, "message_id")) ..
        " arrived but no clear call-to-action link was found in it",
        { message_id = str(l, "message_id"), confidence = str(l, "confidence") })
end

function Client:get_usage() return self:_call("GET", "/usage") end
function Client:get_health() return self:_call("GET", "/health") end

-- ---------------------------------------------------------------- webhooks
-- SHA-256 and HMAC written out (FIPS 180-4, RFC 2104) on Lua 5.3 integers,
-- so webhook checks need no C module.

local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local MASK = 0xffffffff
local function rotr(x, n) return ((x >> n) | (x << (32 - n))) & MASK end

local function sha256(msg)
  local h = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
  local len = #msg
  msg = msg .. "\128" .. string.rep("\0", (55 - len) % 64) .. string.pack(">I8", len * 8)
  local w = {}
  for chunk = 1, #msg, 64 do
    for i = 0, 15 do w[i] = string.unpack(">I4", msg, chunk + i * 4) end
    for i = 16, 63 do
      local s0 = rotr(w[i - 15], 7) ~ rotr(w[i - 15], 18) ~ (w[i - 15] >> 3)
      local s1 = rotr(w[i - 2], 17) ~ rotr(w[i - 2], 19) ~ (w[i - 2] >> 10)
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & MASK
    end
    local a, b, c, d, e, f, g, hh = h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8]
    for i = 0, 63 do
      local S1 = rotr(e, 6) ~ rotr(e, 11) ~ rotr(e, 25)
      local ch = (e & f) ~ ((~e) & g)
      local t1 = (hh + S1 + ch + K[i + 1] + w[i]) & MASK
      local S0 = rotr(a, 2) ~ rotr(a, 13) ~ rotr(a, 22)
      local maj = (a & b) ~ (a & c) ~ (b & c)
      local t2 = (S0 + maj) & MASK
      hh, g, f, e, d, c, b, a = g, f, e, (d + t1) & MASK, c, b, a, (t1 + t2) & MASK
    end
    h[1] = (h[1] + a) & MASK; h[2] = (h[2] + b) & MASK; h[3] = (h[3] + c) & MASK; h[4] = (h[4] + d) & MASK
    h[5] = (h[5] + e) & MASK; h[6] = (h[6] + f) & MASK; h[7] = (h[7] + g) & MASK; h[8] = (h[8] + hh) & MASK
  end
  return string.pack(">I4I4I4I4I4I4I4I4", table.unpack(h))
end

function M.hmac_sha256(key, data)
  if #key > 64 then key = sha256(key) end
  key = key .. string.rep("\0", 64 - #key)
  local ipad = key:gsub(".", function(c) return string.char(c:byte() ~ 0x36) end)
  local opad = key:gsub(".", function(c) return string.char(c:byte() ~ 0x5c) end)
  return sha256(opad .. sha256(ipad .. data))
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = (a << 16) | ((b or 0) << 8) | (c or 0)
    out[#out + 1] = B64:sub((n >> 18) + 1, (n >> 18) + 1) .. B64:sub(((n >> 12) & 63) + 1, ((n >> 12) & 63) + 1) ..
      (b and B64:sub(((n >> 6) & 63) + 1, ((n >> 6) & 63) + 1) or "=") ..
      (c and B64:sub((n & 63) + 1, (n & 63) + 1) or "=")
  end
  return table.concat(out)
end

--- Verifies a webhook delivery and returns the decoded event.
-- body MUST be the raw bytes as received. tolerance = 0 skips the replay
-- check (tests only); the default is 300 seconds.
function M.verify_webhook(secret, timestamp, signature, body, tolerance)
  if not secret or secret == "" then error("a signing secret is required", 2) end
  tolerance = tolerance or 300
  timestamp, signature = tostring(timestamp or ""), tostring(signature or "")
  if timestamp == "" or signature == "" then
    raise("InvalidSignatureError", "best-tempmail: missing timestamp or signature")
  end
  local provided = (signature:match(",(.*)$") or signature):match("^%s*(.-)%s*$")
  local expected = base64(M.hmac_sha256(secret, timestamp .. "." .. body))
  -- Constant time once the lengths match.
  local diff = (#expected == #provided) and 0 or 1
  if diff == 0 then
    for i = 1, #expected do diff = diff | (expected:byte(i) ~ provided:byte(i)) end
  end
  if diff ~= 0 then raise("InvalidSignatureError", "best-tempmail: webhook signature does not match") end
  if tolerance > 0 then
    local ts = tonumber(timestamp)
    if not ts then raise("InvalidSignatureError", "best-tempmail: timestamp is not a unix time") end
    if math.abs(os.time() - ts) > tolerance then
      raise("InvalidSignatureError", "best-tempmail: timestamp outside the tolerance")
    end
  end
  local event = cjson.decode(body)
  if event == nil then raise("InvalidSignatureError", "best-tempmail: body is not JSON") end
  return event
end

M.Client = Client
return M
