---@diagnostic disable: duplicate-set-field, need-check-nil
-- The :Outpost command and the editor-side behaviour around it.

local eq = MiniTest.expect.equality
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))

local notified ---@type string[]
local real_notify = vim.notify

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            notified = {}
            vim.notify = function(msg)
                table.insert(notified, msg)
            end
            require("outpost.util").notify = function(msg)
                table.insert(notified, msg)
            end
            vim.g.loaded_outpost = nil
            vim.cmd.source(vim.fs.joinpath(root, "plugin", "outpost.lua"))
        end,
        post_case = function()
            vim.notify = real_notify
            vim.cmd("silent! %bwipeout!")
        end,
    },
})

T["completes subcommands"] = function()
    eq(
        vim.fn.getcompletion("Outpost ", "cmdline"),
        { "attach", "browse", "connect", "list", "reload", "restart", "stop", "sync" }
    )
    eq(vim.fn.getcompletion("Outpost co", "cmdline"), { "connect" })
end

T["completes hosts from the ssh config"] = function()
    require("outpost.util").ssh_hosts = function()
        return { "gamma", "alpha", "alpine" }
    end
    eq(vim.fn.getcompletion("Outpost connect ", "cmdline"), { "alpha", "alpine", "gamma" })
    eq(vim.fn.getcompletion("Outpost connect alp", "cmdline"), { "alpha", "alpine" })
    eq(vim.fn.getcompletion("Outpost connect alpi", "cmdline"), { "alpine" })
end

T["completes remote directories for connect and browse only"] = function()
    local asked = {}
    require("outpost.remote").dirs = function(host, prefix)
        table.insert(asked, host .. ":" .. prefix)
        return { "/srv/app/", "/srv/api/" }
    end
    eq(vim.fn.getcompletion("Outpost connect box /srv/a", "cmdline"), { "/srv/app/", "/srv/api/" })
    eq(vim.fn.getcompletion("Outpost browse box /srv/a", "cmdline"), { "/srv/app/", "/srv/api/" })
    eq(vim.fn.getcompletion("Outpost list box /srv/a", "cmdline"), {})
    eq(asked, { "box:/srv/a", "box:/srv/a" })
end

T["completes session names for stop and restart"] = function()
    require("outpost.remote").list = function(host, quick)
        eq({ host, quick }, { "box", true })
        return { { name = "app-1", dir = "/srv/app" }, { name = "web-2", dir = "/srv/web" } }
    end
    eq(vim.fn.getcompletion("Outpost stop box ", "cmdline"), { "app-1", "web-2" })
    eq(vim.fn.getcompletion("Outpost restart box w", "cmdline"), { "web-2" })
    eq(vim.fn.getcompletion("Outpost attach box a", "cmdline"), { "app-1" })
end

T["explains wrong usage instead of failing"] = function()
    vim.cmd("Outpost frobnicate box")
    eq(notified[#notified], "usage: :Outpost {attach|browse|connect|list|reload|restart|stop|sync} {host} ...")
    vim.cmd("Outpost connect")
    eq(notified[#notified], "usage: :Outpost connect {host} [dir]")
    vim.cmd("Outpost stop box")
    eq(notified[#notified], "usage: :Outpost stop[!] {host} {session}")
    vim.cmd("Outpost restart box")
    eq(notified[#notified], "usage: :Outpost restart[!] {host} {session}")
end

T["dispatches to the Lua API"] = function()
    local calls = {}
    local outpost = require("outpost")
    for _, name in ipairs({ "connect", "browse", "sync", "list", "stop", "restart", "attach", "pick" }) do
        outpost[name] = function(...)
            table.insert(calls, { name, ... })
        end
    end
    vim.cmd("Outpost connect box /srv/app")
    vim.cmd("Outpost connect box")
    vim.cmd("Outpost browse box")
    vim.cmd("Outpost sync box")
    vim.cmd("Outpost list box")
    vim.cmd("Outpost stop box app-1")
    vim.cmd("Outpost restart box app-1")
    vim.cmd("Outpost attach box app-1")
    vim.cmd("Outpost")
    eq(calls, {
        { "connect", "box", "/srv/app" },
        { "connect", "box" },
        { "browse", "box" },
        { "sync", "box" },
        { "list", "box" },
        { "stop", "box", "app-1", { force = false } },
        { "restart", "box", "app-1", { force = false } },
        { "attach", "box", "app-1" },
        { "pick" },
    })
end

T["open mode falls back to a tab when the window cannot be handed over"] = function()
    local outpost = require("outpost")
    outpost.setup({ open = "replace" })
    eq(outpost.open_mode(), "tab") -- the test run has no UI attached
    outpost.setup({ open = "external" })
    eq(outpost.open_mode(), "external")
end

T["replace mode refuses to connect over unsaved changes"] = function()
    local outpost = require("outpost")
    outpost.open_mode = function()
        return "replace"
    end
    local prepared = false
    outpost.prepare = function()
        prepared = true
    end
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "not saved" })
    outpost.connect("box", "/srv/app")
    eq(prepared, false)
    eq(notified[#notified]:match("^save or discard your changes first") ~= nil, true)
end

T["recent projects: newest first, no duplicates, capped"] = function()
    local outpost = require("outpost")
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    eq(outpost.recent(), {})
    outpost.remember("a", "/one")
    outpost.remember("b", "/two")
    outpost.remember("a", "/one")
    eq(outpost.recent(), { { host = "a", dir = "/one" }, { host = "b", dir = "/two" } })
    for i = 1, 30 do
        outpost.remember("h", "/dir" .. i)
    end
    eq(#outpost.recent(), 20)
    eq(outpost.recent()[1], { host = "h", dir = "/dir30" })
end

T["the directory prompt opens at once in the remote home and completes from the host"] = function()
    local outpost = require("outpost")
    require("outpost.remote").home = function()
        error("the host must not be asked before the prompt shows")
    end
    require("outpost.remote").dirs = function(_, prefix)
        return { prefix .. "x/" }
    end
    local seen, connected
    vim.ui.input = function(opts, on_confirm)
        seen = opts
        on_confirm("/home/u/proj")
    end
    outpost.connect = function(host, dir)
        connected = { host, dir }
    end
    outpost.ask_dir("box")
    eq(seen.prompt, "box directory: ")
    eq(seen.default, "~/")
    eq(vim.fn.getcompletion("/home/u/p", seen.completion), { "/home/u/px/" })
    eq(connected, { "box", "/home/u/proj" })
end

T["folders with spaces survive completion and the command line"] = function()
    local asked = {}
    require("outpost.remote").dirs = function(_, prefix)
        table.insert(asked, prefix)
        return { "/srv/my project/", "/srv/plain/" }
    end
    local got
    require("outpost").connect = function(_, dir)
        got = dir
    end
    local offered = vim.fn.getcompletion("Outpost connect box /srv/", "cmdline")
    eq(offered, { [[/srv/my\ project/]], "/srv/plain/" })
    vim.cmd("Outpost connect box " .. offered[1])
    eq(got, "/srv/my project/")

    -- completing further inside it: the host is asked about the real path
    vim.fn.getcompletion([[Outpost connect box /srv/my\ project/sub]], "cmdline")
    eq(asked[#asked], "/srv/my project/sub")
end

T["inside a session, :Outpost switches sessions even though the plugin is loaded"] = function()
    -- a synced config installs the plugin on the host too; there the command
    -- must still reach the session's own switcher
    local got, completed = {}, nil
    vim.g.outpost_session = { name = "a-1" }
    _G.OutpostCommand = function(fargs)
        table.insert(got, fargs)
    end
    _G.OutpostComplete = function(arglead, line)
        completed = { arglead, line }
        return { "b-2" }
    end
    local listed
    require("outpost").list = function(host)
        listed = host
    end

    vim.cmd("Outpost")
    vim.cmd("Outpost switch b-2")
    vim.cmd("Outpost open /srv/other")
    eq(got, { {}, { "switch", "b-2" }, { "open", "/srv/other" } })
    vim.cmd("Outpost list box") -- the rest still works as on any machine
    eq(listed, "box")

    local offered = vim.fn.getcompletion("Outpost ", "cmdline")
    eq(vim.tbl_contains(offered, "switch") and vim.tbl_contains(offered, "open"), true)
    eq(vim.fn.getcompletion("Outpost switch ", "cmdline"), { "b-2" })
    eq(completed, { "", "Outpost switch " })

    vim.g.outpost_session, _G.OutpostCommand, _G.OutpostComplete = nil, nil, nil
    eq(vim.tbl_contains(vim.fn.getcompletion("Outpost ", "cmdline"), "switch"), false)
end

T["stop! and restart! force, in either spelling; reload reaches the host or this session"] = function()
    local calls = {}
    local outpost = require("outpost")
    for _, name in ipairs({ "stop", "restart", "reload" }) do
        outpost[name] = function(...)
            table.insert(calls, { name, ... })
        end
    end
    vim.cmd("Outpost stop! box app-1")
    vim.cmd("Outpost! restart box app-1")
    vim.cmd("Outpost reload box")
    vim.cmd("Outpost reload box app-1")
    eq(calls, {
        { "stop", "box", "app-1", { force = true } },
        { "restart", "box", "app-1", { force = true } },
        { "reload", "box" },
        { "reload", "box", "app-1" },
    })
    -- session names complete after the forced form too
    require("outpost.remote").list = function()
        return { { name = "app-1" } }
    end
    eq(vim.fn.getcompletion("Outpost stop! box ", "cmdline"), { "app-1" })

    -- inside a session, a bare reload means this session
    local own = {}
    vim.g.outpost_session = { name = "a-1" }
    _G.OutpostCommand = function(fargs)
        table.insert(own, fargs)
    end
    vim.cmd("Outpost reload")
    vim.cmd("Outpost reload box")
    vim.g.outpost_session, _G.OutpostCommand = nil, nil
    eq(own, { { "reload" } })
    eq(calls[#calls], { "reload", "box" })
end

return T
