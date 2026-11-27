-- The helper on your own machine that a remote session can ask for two
-- things: what is on the clipboard, and to open a web link. Run with
-- `nvim -l`, one per tunnel, in the background:
--
--   nvim -l agent.lua {socket} {tunnel control socket} [clipboard] [open]
--
-- It listens on {socket}, which the tunnel makes reachable from the host, and
-- exits when the tunnel is gone. It is deliberately not Neovim's own RPC:
-- whoever reaches this socket can do these two things and nothing else.
--
-- One request per connection, one line each way:
--   paste           ->  ok {clipboard, base64}
--   open {url}      ->  ok            (http and https only)
--   anything else   ->  err {reason}

local sock, ctl = _G.arg[1], _G.arg[2]
local allow = {}
for i = 3, #_G.arg do
    allow[_G.arg[i]] = true
end
if not sock or not ctl then
    io.stderr:write("usage: nvim -l agent.lua {socket} {control socket} [clipboard] [open]\n")
    os.exit(2)
end

local uv = vim.uv
local MAX_CLIPBOARD = 1024 * 1024

---@return string? text
local function clipboard()
    -- for the test suite, which has no clipboard to read
    local fake = vim.env.OUTPOST_TEST_CLIPBOARD
    if fake then
        local f = io.open(fake, "rb")
        local text = f and f:read("*a")
        if f then
            f:close()
        end
        return text
    end
    -- no clipboard tool here (wl-paste, xclip, ...): say so, rather than
    -- answer with an empty clipboard; the session then pastes its last yank
    if vim.fn.has("clipboard") ~= 1 then
        return nil
    end
    local ok, text = pcall(vim.fn.getreg, "+")
    if not ok or type(text) ~= "string" then
        return nil
    end
    return text
end

---@param url string
---@return boolean
local function open(url)
    local fake = vim.env.OUTPOST_TEST_OPENED
    if fake then
        local f = assert(io.open(fake, "a"))
        f:write(url .. "\n")
        f:close()
        return true
    end
    local ok, cmd = pcall(vim.ui.open, url)
    return ok and cmd ~= nil
end

---@param line string
---@return string reply
local function answer(line)
    if line == "paste" then
        if not allow.clipboard then
            return "err clipboard access is turned off"
        end
        local text = clipboard()
        if not text then
            return "err the clipboard could not be read"
        end
        if #text > MAX_CLIPBOARD then
            return "err the clipboard is too large"
        end
        return "ok " .. vim.base64.encode(text)
    end
    local url = line:match("^open (.+)$")
    if url then
        if not allow.open then
            return "err opening links is turned off"
        end
        -- web links only: other schemes can start programs on this machine
        if not url:match("^https?://[^%s%c]+$") then
            return "err not a web link"
        end
        return open(url) and "ok" or "err the link could not be opened"
    end
    return "err unknown request"
end

os.remove(sock)
local server = assert(uv.new_pipe(false))
assert(server:bind(sock))
uv.fs_chmod(sock, 384) -- 0600
assert(server:listen(16, function(err)
    if err then
        return
    end
    local client = assert(uv.new_pipe(false))
    server:accept(client)
    local buffer = ""
    local answered = false
    client:read_start(function(rerr, data)
        if rerr or not data then
            if not client:is_closing() then
                client:close()
            end
            return
        end
        buffer = buffer .. data
        local line = buffer:match("^([^\n]*)\n")
        if (line or #buffer > 8192) and not answered then
            answered = true
            -- on the main loop: reading the clipboard and opening links are
            -- not allowed inside this callback
            vim.schedule(function()
                local reply = line and answer(line) or "err the request is too long"
                client:write(reply .. "\n", function()
                    if not client:is_closing() then
                        client:close()
                    end
                end)
            end)
        end
    end)
end))

-- leave when the tunnel is gone
local running = true
local watch = assert(uv.new_timer())
watch:start(3000, 3000, function()
    if not uv.fs_stat(ctl) then
        running = false
    end
end)
while running do
    vim.wait(1000, function()
        return not running
    end, 100)
end
watch:close()
server:close()
os.remove(sock)
os.exit(0)
