-- Entry point for bin/outpost, run with `nvim -l`. Progress goes to stderr;
-- stdout carries one machine-readable result for the shell wrapper.

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
vim.opt.rtp:prepend(root)

local function fail(msg)
    io.stderr:write("outpost: " .. msg .. "\n")
    os.exit(1)
end

local args = vim.deepcopy(_G.arg or {})
local command = table.remove(args, 1)

-- --force (stop, restart): even with a display attached, unsaved changes or
-- programs running in the session
local force = false
for i = #args, 1, -1 do
    if args[i] == "--force" then
        table.remove(args, i)
        force = true
    end
end

---Stop a session, or say why it was left running and exit.
---@param host string
---@param name string
---@param verb string
local function stop_or_fail(host, name, verb)
    local remote = require("outpost.remote")
    local stopped, serr, block = remote.stop(host, name, { force = force })
    if block then
        io.stderr:write(
            "outpost: "
                .. remote.describe_block(name, block, ("`outpost %s --force %s %s`"):format(verb, host, name))
                .. "\n"
        )
        os.exit(4)
    end
    return stopped, serr
end

-- optional user settings for the CLI: a Lua file returning the options table
local opts_file = vim.fs.joinpath(vim.fn.stdpath("config"), "outpost.lua")
local opts = {}
if vim.uv.fs_stat(opts_file) then
    local ok, loaded = pcall(dofile, opts_file)
    if ok and type(loaded) == "table" then
        opts = loaded
    else
        fail("could not load " .. opts_file .. ": " .. tostring(loaded))
    end
end

local outpost = require("outpost")
outpost.setup(opts)
local remote = require("outpost.remote")

if command == "connect" then
    local force_sync, reattach, link = false, nil, nil
    while args[1] and args[1]:sub(1, 2) == "--" do
        local flag = table.remove(args, 1)
        if flag == "--sync" then
            force_sync = true
        elseif flag == "--reattach" then
            reattach = table.remove(args, 1)
        elseif flag == "--link" then
            link = table.remove(args, 1)
        else
            fail("unknown option: " .. flag)
        end
    end
    if not args[1] then
        fail("usage: outpost [--sync] <host> [dir]")
    end
    local conn, err = outpost.prepare(args[1], args[2], { force_sync = force_sync, reattach = reattach, link = link })
    if not conn then
        if err == outpost.SESSION_ENDED then
            io.stderr:write("outpost: " .. err .. "\n")
            os.exit(3) -- tells the wrapper to stop reconnecting
        end
        fail(err or "connection failed")
    end
    ---@cast conn outpost.Connection
    io.stdout:write(
        ("%s\t%s\t%s\t%s\t%s\t%s\n"):format(
            conn.tunnel.sock,
            conn.tunnel.ctl,
            conn.host,
            conn.session.name,
            conn.session.dir,
            conn.link
        )
    )
elseif command == "attach" then
    if not args[2] then
        fail("usage: outpost attach <host> <session>")
    end
    local conn, err = outpost.prepare(args[1], nil, { reattach = args[2] })
    if not conn then
        fail(
            err == outpost.SESSION_ENDED and ("no session %s on %s"):format(args[2], args[1])
                or err
                or "connection failed"
        )
    end
    ---@cast conn outpost.Connection
    io.stdout:write(
        ("%s\t%s\t%s\t%s\t%s\t%s\n"):format(
            conn.tunnel.sock,
            conn.tunnel.ctl,
            conn.host,
            conn.session.name,
            conn.session.dir,
            conn.link
        )
    )
elseif command == "list" then
    if not args[1] then
        fail("usage: outpost list <host>")
    end
    local sessions, err = remote.list(args[1])
    if not sessions then
        fail(err or "could not list sessions")
    end
    ---@cast sessions outpost.Session[]
    for _, s in ipairs(sessions) do
        local flags = {}
        if (s.uis or 0) > 0 then
            table.insert(flags, "attached")
        end
        if s.stale then
            table.insert(flags, "older setup")
        end
        if s.hung then
            table.insert(flags, "not responding")
        end
        io.stdout:write(("%s\t%s\t%s\n"):format(s.name, s.dir, table.concat(flags, ", ")))
    end
elseif command == "restart" then
    if not args[2] then
        fail("usage: outpost restart <host> <session>")
    end
    local sessions, err = remote.list(args[1])
    if not sessions then
        fail(err or "could not list sessions")
    end
    ---@cast sessions outpost.Session[]
    local dir
    for _, s in ipairs(sessions) do
        if s.name == args[2] then
            dir = s.dir
        end
    end
    if not dir then
        fail(("no session %s on %s"):format(args[2], args[1]))
    end
    local stopped, serr = stop_or_fail(args[1], args[2], "restart")
    if not stopped then
        fail(serr or ("could not stop %s on %s"):format(args[2], args[1]))
    end
    io.stdout:write(dir .. "\n") -- the wrapper connects to it again
elseif command == "stop" then
    if not args[2] then
        fail("usage: outpost stop <host> <session>")
    end
    local stopped, serr = stop_or_fail(args[1], args[2], "stop")
    if stopped then
        io.stderr:write(("outpost: stopped %s on %s\n"):format(args[2], args[1]))
    else
        fail(serr or ("no session %s on %s"):format(args[2], args[1]))
    end
else
    fail("unknown command: " .. tostring(command))
end
