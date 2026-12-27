# best-tempmail for Lua

Disposable email inboxes for automated tests. Create a throwaway address, wait for the
email, and get the verification code or the link to click. Lua 5.3 or newer, with
LuaSocket, LuaSec and lua-cjson.

```sh
luarocks install best-tempmail
```

```lua
local btm = require("best_tempmail")
local client = btm.new{ api_key = os.getenv("BTM_API_KEY") }

client:with_inbox(function(inbox)       -- deleted afterwards, even if this raises
  sign_up(inbox.address)
  local code = client:wait_for_code(inbox.address, 60, { subject = "verify" })
end)
```

Get a key at [best-tempmail.com/api](https://best-tempmail.com/api). Without one the free
tier applies.

## What the wait does right

- It looks at mail that **already arrived** before long-polling, so a fast email is never missed.
- With a filter it polls the listing instead, because the long poll cannot filter.
- The timeout is yours: it keeps waiting across as many 50-second polls as it takes.
- `wait_for_code` raises an `ExtractionError` if the mail held no code, rather than returning "".

## Search

```lua
client:list_messages(address, { from = "github", subject = "verify", to = "+signup", body = "click",
  exclude_from = "newsletter", attachment_type = "pdf", has_code = true, order = "oldest", limit = 50 })
```

An unknown option raises, so a typo never quietly matches everything.

## Errors

Errors are tables with a `kind` and a readable `tostring()`:

```lua
local ok, e = pcall(client.get_usage, client)
if btm.is_error(e, "ApiError") and e.status == 429 then
  socket.sleep(e.retry_after or 30)
end
```

Kinds: `ApiError` (`status`, `server_message`, `request_id`, `retry_after`), `NoMessageError`,
`ExtractionError` (`message_id`), `InvalidSignatureError`, `TransportError`. Deleting an inbox
that is already gone is not an error. `tostring(client)` never shows your key.

## Webhooks

```lua
-- timestamp and signature come from the delivery's headers
local event = btm.verify_webhook(secret, timestamp, signature, raw_body)
```

Pass the raw body exactly as received. It raises `InvalidSignatureError` on a bad signature or a
timestamp more than 5 minutes off. SHA-256 is built in, so no extra crypto module is needed.

## Tests

```sh
python3 tests/mock_server.py 8765 &
lua tests/test_client.lua
```

MIT licensed.
