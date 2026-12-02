---@diagnostic disable: duplicate-set-field, need-check-nil
-- The editor-facing half of the plugin: showing a connection, the interactive
-- pickers and the list / stop / sync commands. The host is stubbed.

local eq = MiniTest.expect.equality

local notes ---@type string[]
local closed ---@type outpost.Tunnel[]
local tunnel_up ---@type boolean what ssh.alive() reports
local outpost, remote
local real = { select = vim.ui.select, input = vim.ui.input, cmd = vim.cmd }

local function conn(name)
    return {
        host = "box",
        session = { name = name or "app-1", dir = "/srv/app", sock = "/r/app-1.sock", state = "started" },
        tunnel = { host = "box", sock = "/run/l.sock", ctl = "/run/l.sock.ctl" },
        link = "abc123",
    }
end

---The options a stand-in prepare() was given, without the progress line.
local function without_progress(opts)
    local copy = vim.deepcopy(opts or {})
    copy.progress = nil
    return next(copy) and copy or nil
end

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            notes, closed = {}, {}
            outpost = require("outpost")
            remote = require("outpost.remote")
            require("outpost.util").notify = function(msg)
                table.insert(notes, msg)
            end
            require("outpost.ssh").close = function(tunnel)
                table.insert(closed, tunnel)
            end
            tunnel_up = true
            require("outpost.ssh").alive = function()
                return tunnel_up
            end
            outpost.setup({ open = "tab" })
            -- the helper process is covered end to end in test_e2e.lua
            outpost._start_helper = function() end
            os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-sessions.json"))
        end,
        post_case = function()
            vim.ui.select, vim.ui.input, vim.cmd = real.select, real.input, real.cmd
            vim.cmd("silent! tabonly!")
            vim.cmd("silent! %bwipeout!")
        end,
    },
})

-- Showing a connection ------------------------------------------------------

T["connect"] = MiniTest.new_set()

T["connect"]["reports a failed connection"] = function()
    outpost.prepare = function()
        return nil, "cannot reach box: timeout"
    end
    outpost.connect("box", "/srv/app")
    eq(notes, { "cannot reach box: timeout" })
end

T["connect"]["tab mode shows the session in a terminal tab and cleans up after it"] = function()
    outpost.prepare = function(host, dir, opts)
        eq({ host, dir, without_progress(opts) }, { "box", "/srv/app", { force_sync = true } })
        return conn()
    end
    outpost.ui_cmd = function(_)
        return { "sh", "-c", "sleep 30" }
    end
    outpost.connect("box", "/srv/app", { force_sync = true })

    eq(vim.fn.tabpagenr("$"), 2)
    local buf = vim.api.nvim_get_current_buf()
    eq(vim.bo[buf].buftype, "terminal")
    eq(vim.api.nvim_buf_get_name(buf), "outpost://box/app-1")

    vim.fn.jobstop(vim.bo[buf].channel)
    vim.wait(3000, function()
        return not vim.api.nvim_buf_is_valid(buf)
    end, 20)
    eq(vim.api.nvim_buf_is_valid(buf), false)
    eq(closed, { conn().tunnel })
end

T["connect"]["tab mode reconnects in place when the connection is lost"] = function()
    outpost.reconnect_delays = { 0 }
    local prepared = {}
    outpost.prepare = function(host, dir, opts)
        table.insert(prepared, { host, dir, without_progress(opts) })
        if #prepared == 2 then
            return nil, "cannot reach box: timeout" -- the first retry still has no network
        end
        return conn()
    end
    outpost.ui_cmd = function(_)
        return { "sh", "-c", "sleep 30" }
    end
    outpost.connect("box", "/srv/app")
    local win = vim.api.nvim_get_current_win()
    local first = vim.api.nvim_get_current_buf()

    tunnel_up = false -- the link dies, taking the display with it
    vim.fn.jobstop(vim.bo[first].channel)
    vim.wait(4000, function()
        return #prepared == 3 and vim.api.nvim_win_get_buf(win) ~= first
    end, 20)

    -- retried until it worked, asking only to reattach to the same session
    eq(prepared[2], { "box", "/srv/app", { reattach = "app-1", link = "abc123" } })
    eq(prepared[3], { "box", "/srv/app", { reattach = "app-1", link = "abc123" } })
    local second = vim.api.nvim_win_get_buf(win)
    eq(vim.bo[second].buftype, "terminal")
    eq(second ~= first, true)
    eq(vim.tbl_contains(notes, "connection to box lost; the session keeps running. Reconnecting..."), true)
    eq(vim.tbl_contains(notes, "reconnected to box"), true)
    tunnel_up = true
    vim.fn.jobstop(vim.bo[second].channel)
end

T["connect"]["reconnecting stops when the session has ended or the attempts run out"] = function()
    outpost.reconnect_delays = { 0 }
    outpost.reconnect_attempts = 3
    local tries = 0
    outpost.prepare = function()
        tries = tries + 1
        return nil, outpost.SESSION_ENDED
    end
    local result = "pending"
    outpost._reconnect(conn(), function(new)
        result = new
    end)
    vim.wait(2000, function()
        return result ~= "pending"
    end, 10)
    eq({ result, tries }, { nil, 1 })
    eq(notes[#notes], "session app-1 on box has ended")

    tries, result = 0, "pending"
    outpost.prepare = function()
        tries = tries + 1
        return nil, "cannot reach box: timeout"
    end
    outpost._reconnect(conn(), function(new)
        result = new
    end)
    vim.wait(2000, function()
        return result ~= "pending"
    end, 10)
    eq({ result, tries }, { nil, 3 })
    eq(notes[#notes], "gave up reconnecting to box; use :Outpost connect when the network is back")
end

T["connect"]["external mode starts the terminal command and closes the tunnel when it exits"] = function()
    local marker = vim.fn.tempname()
    outpost.setup({ open = "external", terminal_cmd = { "sh", "-c", 'printf "%s " "$@" > ' .. marker, "term" } })
    outpost.external_min_seconds = 0
    outpost.prepare = function()
        return conn()
    end
    outpost.connect("box", "/srv/app")
    vim.wait(3000, function()
        return #closed == 1
    end, 20)
    eq(closed, { conn().tunnel })
    eq(vim.fn.tabpagenr("$"), 1)
    -- the terminal was given the command that shows the remote UI
    eq(vim.trim(vim.fn.readfile(marker)[1]), vim.v.progpath .. " --remote-ui --server /run/l.sock")
end

T["connect"]["replace mode hands this window to the session"] = function()
    outpost.open_mode = function()
        return "replace"
    end
    outpost.prepare = function()
        return conn()
    end
    local ran = {}
    vim.cmd = setmetatable({}, {
        __call = function(_, command)
            table.insert(ran, command)
        end,
        __index = real.cmd,
    })
    outpost.connect("box", "/srv/app")
    vim.cmd = real.cmd
    eq(ran, { "connect! /run/l.sock" })
    eq(closed, {}) -- the tunnel must stay: the window now lives on it
end

T["ui_cmd attaches this Neovim to the tunnel socket"] = function()
    eq(outpost.ui_cmd(conn()), { vim.v.progpath, "--remote-ui", "--server", "/run/l.sock" })
end

-- list / stop / sync --------------------------------------------------------

T["list"] = MiniTest.new_set()

T["list"]["shows the sessions"] = function()
    remote.list = function()
        return { { name = "app-1", dir = "/srv/app" }, { name = "web-2", dir = "/srv/web" } }
    end
    outpost.list("box")
    eq(notes, { "sessions on box:\n  app-1  /srv/app\n  web-2  /srv/web" })

    notes = {}
    remote.list = function()
        return {
            { name = "app-1", dir = "/srv/app", uis = 1, stale = true },
            { name = "web-2", dir = "/srv/web", uis = 0, stale = true },
        }
    end
    outpost.list("box")
    eq(notes, { "sessions on box:\n  app-1  /srv/app  (attached, older setup)\n  web-2  /srv/web  (older setup)" })
end

T["list"]["says so when there are none, and reports errors"] = function()
    remote.list = function()
        return {}
    end
    outpost.list("box")
    remote.list = function()
        return nil, "connection refused"
    end
    outpost.list("box")
    eq(notes, { "no sessions on box", "connection refused" })
end

T["stop reports whether a session was stopped"] = function()
    remote.stop = function(_, name)
        return name == "app-1"
    end
    outpost.stop("box", "app-1")
    outpost.stop("box", "nope")
    eq(notes, { "stopped app-1 on box", "no session nope on box" })
end

T["attach connects to a session by name, or says it is not there"] = function()
    local asked
    outpost.prepare = function(host, dir, opts)
        asked = { host, dir, without_progress(opts) }
        return nil, outpost.SESSION_ENDED
    end
    outpost.attach("box", "app-1")
    eq(asked, { "box", nil, { reattach = "app-1" } })
    eq(notes, { "no session app-1 on box" })
end

T["connecting says when a session's layout was restored"] = function()
    local remote_mod = require("outpost.remote")
    remote_mod.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = true, has = {} }
    end
    require("outpost.sync").run = function()
        return true, "up to date"
    end
    local wanted
    remote_mod.start = function(_, dir, opts)
        wanted = { dir, opts.name, opts.reattach }
        return {
            name = "app-1",
            dir = "/srv/app",
            sock = "/r/a.sock",
            nvim = "/r/nvim",
            state = "started",
            restored = 4,
        }
    end
    require("outpost.ssh").tunnel = function()
        return { host = "box", sock = "/run/l.sock", ctl = "/run/l.sock.ctl" }
    end
    local conn = outpost.prepare("box", "/srv/app", { session = "app-1" })
    eq(wanted, { "/srv/app", "app-1", false })
    eq(conn.session.restored, 4)
    eq(notes[#notes], "restored the layout of its last run (4 files)")
end

T["connecting gives each display its own link and introduces it to the session"] = function()
    local remote_mod = require("outpost.remote")
    remote_mod.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = true, has = {} }
    end
    require("outpost.sync").run = function()
        return true, "up to date"
    end
    local asked = {}
    remote_mod.start = function(_, _, opts)
        table.insert(asked, opts)
        if opts.reattach and opts.name == "gone-1" then
            return nil, remote_mod.ENDED
        end
        return {
            name = "app-1",
            dir = "/srv/app",
            sock = "/r/run/app-1.sock",
            link = "/r/run/link-" .. opts.link,
            nvim = "/r/nvim",
            state = "running",
        }
    end
    local tunnels = {}
    require("outpost.ssh").tunnel = function(_, sock, session)
        table.insert(tunnels, { sock = sock, link = session.link })
        return { host = "box", sock = sock, ctl = sock .. ".ctl" }
    end
    local ran, ran_opts = {}, {}
    require("outpost.util").system = function(cmd, opts)
        table.insert(ran, cmd)
        table.insert(ran_opts, opts or {})
        return { code = 0, stdout = "", stderr = "" }
    end

    local a = outpost.prepare("box", "/srv/app")
    local b = outpost.prepare("box", "/srv/app")
    eq(#a.link, 12)
    eq(a.link ~= b.link, true) -- two displays never share a link
    eq(tunnels[1].link, "/r/run/link-" .. a.link)

    -- the session is told the link and this display's end of the tunnel
    eq({ ran[1][1], ran[1][2], ran[1][3], ran[1][4] }, { vim.v.progpath, "--server", tunnels[1].sock, "--remote-expr" })
    eq(
        ran[1][5],
        ("luaeval('OutpostClient and OutpostClient(_A[1], _A[2], _A[3])', ['/r/run/link-%s', '%s', 'box'])"):format(
            a.link,
            tunnels[1].sock
        )
    )

    -- with a time limit: a session sitting at a prompt does not answer
    eq(ran_opts[1].timeout, 5000)

    -- reconnecting reuses the link, so the display returns to where it was
    local back = outpost.prepare("box", "/srv/app", { reattach = "app-1", link = a.link })
    eq(back.link, a.link)
    eq({ asked[3].name, asked[3].link, asked[3].reattach }, { "app-1", a.link, true })

    local none, err = outpost.prepare("box", "/srv/app", { reattach = "gone-1" })
    eq({ none, err }, { nil, outpost.SESSION_ENDED })
end

T["restart stops the session and connects to its start directory again"] = function()
    local steps = {}
    remote.list = function()
        return { { name = "app-1", dir = "/srv/app" } }
    end
    remote.stop = function(host, name)
        table.insert(steps, "stop " .. host .. " " .. name)
        return true
    end
    outpost.connect = function(host, dir)
        table.insert(steps, "connect " .. host .. " " .. dir)
    end
    outpost.restart("box", "app-1")
    eq(steps, { "stop box app-1", "connect box /srv/app" })

    outpost.restart("box", "gone-9")
    eq(notes[#notes], "no session gone-9 on box")
    remote.list = function()
        return nil, "connection refused"
    end
    outpost.restart("box", "app-1")
    eq(notes[#notes], "connection refused")
    eq(#steps, 2)
end

T["sync"] = MiniTest.new_set()

T["sync"]["installs Neovim when missing, then forces a sync"] = function()
    local steps = {}
    remote.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = false, has = {} }
    end
    remote.install_nvim = function()
        table.insert(steps, "install")
        return true
    end
    require("outpost.sync").run = function(_, _, force)
        table.insert(steps, "sync force=" .. tostring(force))
        return true, "synced config"
    end
    outpost.sync("box")
    eq(steps, { "install", "sync force=true" })
    eq(notes[#notes], "box: synced config")
end

T["sync"]["reports each kind of failure"] = function()
    remote.probe = function()
        return nil, "cannot reach box: timeout"
    end
    outpost.sync("box")

    remote.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = false, has = {} }
    end
    remote.install_nvim = function()
        return false, "installing Neovim failed: disk full"
    end
    outpost.sync("box")

    remote.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = true, has = {} }
    end
    require("outpost.sync").run = function()
        return false, "config sync failed: permission denied"
    end
    outpost.sync("box")

    eq(
        vim.tbl_filter(function(n)
            return not n:match("^installing Neovim %S+ on ")
        end, notes),
        {
            "cannot reach box: timeout",
            "installing Neovim failed: disk full",
            "config sync failed: permission denied",
        }
    )
end

-- Pickers -------------------------------------------------------------------

---Answer successive vim.ui.select menus by label; records what was offered.
local function answer_selects(answers)
    local offered = {}
    vim.ui.select = function(items, opts, on_choice)
        local labels = vim.tbl_map(opts.format_item, items)
        table.insert(offered, { prompt = opts.prompt, labels = labels })
        local want = table.remove(answers, 1)
        for i, label in ipairs(labels) do
            if label == want then
                return on_choice(items[i])
            end
        end
        on_choice(nil)
    end
    return offered
end

T["browse walks directories and connects to the chosen one"] = function()
    remote.home = function()
        return "/home/u"
    end
    remote.dirs = function(_, prefix)
        local tree = {
            ["~"] = { "/home/u/proj/", "/home/u/notes/" },
            ["/home/u/"] = { "/home/u/notes/", "/home/u/proj/" },
            ["/home/u/proj/"] = { "/home/u/proj/src/" },
            ["/home/u/proj/src/"] = {},
        }
        return tree[prefix] or {}
    end
    local connected
    outpost.connect = function(host, dir)
        connected = { host, dir }
    end
    local offered = answer_selects({ "proj/", "src/", "../", "Open /home/u/proj/" })
    outpost.browse("box")

    eq(offered[1], { prompt = "box:/home/u/", labels = { "Open /home/u/", "../", "notes/", "proj/" } })
    eq(offered[2].labels, { "Open /home/u/proj/", "../", "src/" })
    eq(offered[3].labels, { "Open /home/u/proj/src/", "../" })
    eq(offered[4].prompt, "box:/home/u/proj/")
    eq(connected, { "box", "/home/u/proj/" })
end

T["browse starts where asked and stops when cancelled"] = function()
    remote.home = function()
        return "/home/u"
    end
    remote.dirs = function(_, prefix)
        return prefix == "~" and { "/home/u/x/" } or {}
    end
    local connected = false
    outpost.connect = function()
        connected = true
    end
    local offered = answer_selects({ "(cancel)" })
    outpost.browse("box", "~/proj")
    eq(offered[1].prompt, "box:/home/u/proj/")
    eq(connected, false)
end

T["pick"] = MiniTest.new_set()

T["pick"]["offers running sessions first, then recent projects, then hosts"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    outpost.remember("box", "/srv/old")
    outpost.remember("box", "/srv/app")
    require("outpost.util").ssh_hosts = function()
        return { "box" }
    end
    local asked = {}
    remote.list = function(host, quick)
        table.insert(asked, { host, quick })
        return {
            { name = "app-1", dir = "/srv/app", uis = 0, stale = false },
            { name = "web-2", dir = "/srv/web", uis = 1, stale = true },
        }
    end
    local connected
    outpost.connect = function(host, dir, opts)
        connected = { host, dir, opts }
    end
    -- the first menu has nothing to show yet; it looks the sessions up for the next
    answer_selects({ "(cancel)" })
    outpost.pick()
    eq(asked, { { "box", true } }) -- one quick lookup per recent host
    local offered = answer_selects({ "box  /srv/web  (running, attached elsewhere, older setup)" })
    outpost.pick()
    eq(offered[1].labels, {
        "box  /srv/app  (running)",
        "box  /srv/web  (running, attached elsewhere, older setup)",
        "box  /srv/old", -- recent but not running; /srv/app is not repeated
        "box  (choose a directory...)",
    })
    -- a running session is attached to by name, not by the directory it shows
    eq(connected, { "box", "/srv/web", { session = "web-2" } })
end

T["pick"]["an unreachable host just contributes no sessions"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    outpost.remember("box", "/srv/app")
    require("outpost.util").ssh_hosts = function()
        return {}
    end
    remote.list = function()
        return nil, "cannot reach box"
    end
    local offered = answer_selects({ "(cancel)" })
    outpost.pick()
    eq(offered[1].labels, { "box  /srv/app" })
end

T["pick"]["offers recent projects first, then hosts"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    remote.list = function()
        return {}
    end
    outpost.remember("box", "/srv/app")
    require("outpost.util").ssh_hosts = function()
        return { "box", "other" }
    end
    local connected
    outpost.connect = function(host, dir)
        connected = { host, dir }
    end
    local offered = answer_selects({ "box  /srv/app" })
    outpost.pick()
    eq(offered[1].prompt, "Outpost: open")
    eq(offered[1].labels, { "box  /srv/app", "box  (choose a directory...)", "other  (choose a directory...)" })
    eq(connected, { "box", "/srv/app" })
end

T["pick"]["opens at once, and looks the sessions up in the background for the next time"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    outpost.remember("box", "/srv/app")
    require("outpost.util").ssh_hosts = function()
        return {}
    end
    local slow = 600
    remote.list = function()
        local co = coroutine.running()
        vim.defer_fn(function()
            coroutine.resume(co)
        end, slow)
        coroutine.yield()
        return { { name = "web-2", dir = "/srv/web", uis = 0 } }
    end
    local items, shown_after
    local t = vim.uv.hrtime()
    vim.ui.select = function(list)
        items = list
        shown_after = (vim.uv.hrtime() - t) / 1e6
    end
    outpost.pick()
    eq(items ~= nil and shown_after < outpost.pick_wait + 150, true) -- not waiting for a slow host
    eq(#items, 1) -- nothing known about its sessions yet

    vim.wait(3000, function()
        return vim.uv.fs_stat(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-sessions.json")) ~= nil
    end, 20)
    items = nil
    outpost.pick()
    eq(items[1].label, "box  /srv/web  (running)")
    eq(items[1].session, "web-2")
end

T["pick"]["a host that answers quickly: shows what is running now"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    outpost.remember("box", "/srv/app")
    require("outpost.util").ssh_hosts = function()
        return {}
    end
    remote.list = function()
        local co = coroutine.running()
        vim.defer_fn(function()
            coroutine.resume(co)
        end, 50)
        coroutine.yield()
        return { { name = "web-2", dir = "/srv/web", uis = 0 }, { name = "api-3", dir = "/srv/api", uis = 0 } }
    end
    local offered = answer_selects({ "(cancel)" })
    outpost.pick()
    eq(offered[1].labels, { "box  /srv/web  (running)", "box  /srv/api  (running)", "box  /srv/app" })
end

T["pick"]["sessions seen a while ago say when, and an unreachable host keeps what was seen"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    outpost.remember("box", "/srv/app")
    require("outpost.util").ssh_hosts = function()
        return {}
    end
    vim.fn.writefile({
        vim.json.encode({
            box = { time = os.time() - 3 * 3600, sessions = { { name = "app-1", dir = "/srv/app", uis = 0 } } },
        }),
    }, vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-sessions.json"))
    remote.list = function()
        return nil, "cannot reach box"
    end
    local offered = answer_selects({ "(cancel)" })
    outpost.pick()
    eq(offered[1].labels, { "box  /srv/app  (was running 3 h ago)" })
    offered = answer_selects({ "(cancel)" })
    outpost.pick()
    eq(offered[1].labels, { "box  /srv/app  (was running 3 h ago)" })
end

T["pick"]["looks up the recent hosts at the same time"] = function()
    remote.list = function(host)
        local co = coroutine.running()
        vim.defer_fn(function()
            coroutine.resume(co)
        end, 400)
        coroutine.yield()
        return { { name = host .. "-1", dir = "/srv/" .. host, uis = 0 } }
    end
    local done
    local t = vim.uv.hrtime()
    require("outpost.util").async(function()
        outpost._refresh_sessions({ "a", "b", "c" })
        done = (vim.uv.hrtime() - t) / 1e6
    end)
    vim.wait(5000, function()
        return done ~= nil
    end, 10)
    eq(done < 900, true) -- three hosts, 400 ms each
    local known = outpost._known_sessions()
    eq({ known.a.sessions[1].name, known.b.sessions[1].name, known.c.sessions[1].name }, { "a-1", "b-1", "c-1" })
end

T["pick"]["choosing a host asks for the directory"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    remote.list = function()
        return {}
    end
    require("outpost.util").ssh_hosts = function()
        return { "other" }
    end
    local asked
    outpost.ask_dir = function(host)
        asked = host
    end
    answer_selects({ "other  (choose a directory...)" })
    outpost.pick()
    vim.wait(1000, function()
        return asked ~= nil
    end, 10)
    eq(asked, "other")
end

T["pick"]["explains what to do when there is nothing to offer"] = function()
    os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json"))
    require("outpost.util").ssh_hosts = function()
        return {}
    end
    outpost.pick()
    eq(notes, { "no hosts in ~/.ssh/config; use :Outpost connect {host} [dir]" })
end

T["the directory prompt can be cancelled"] = function()
    remote.dirs = function()
        return { "/home/u/x/" }
    end
    local connected = false
    outpost.connect = function()
        connected = true
    end
    vim.ui.input = function(_, on_confirm)
        on_confirm(nil)
    end
    outpost.ask_dir("box")
    eq(connected, false)
end

T["handing over the window"] = MiniTest.new_set()

local function record_vim_cmd()
    local ran = {}
    vim.cmd = setmetatable({}, {
        __call = function(_, command)
            table.insert(ran, command)
        end,
        __index = real.cmd,
    })
    return ran
end

T["handing over the window"]["is called off when something was typed while connecting"] = function()
    outpost.open_mode = function()
        return "replace"
    end
    outpost.prepare = function()
        -- the user keeps typing during the second or two a connect takes
        vim.api.nvim_buf_set_lines(0, 0, -1, false, { "typed while connecting" })
        return conn()
    end
    local ran = record_vim_cmd()
    outpost.connect("box", "/srv/app")
    vim.cmd = real.cmd
    eq(ran, {}) -- no `connect!`: the local Neovim, and the text, stay
    eq(closed, { conn().tunnel }) -- and the tunnel that was opened is not left behind
    eq(notes[#notes]:match("^save or discard your changes first") ~= nil, true)
end

T["handing over the window"]["is refused while a local terminal is running something"] = function()
    outpost.open_mode = function()
        return "replace"
    end
    local prepared = false
    outpost.prepare = function()
        prepared = true
        return conn()
    end
    vim.cmd.tabnew()
    local job
    if vim.fn.has("nvim-0.11") == 1 then
        job = vim.fn.jobstart({ "sh", "-c", "sleep 30" }, { term = true })
    else
        job = vim.fn.termopen({ "sh", "-c", "sleep 30" }) ---@diagnostic disable-line: deprecated
    end
    vim.cmd.tabprevious()
    local ran = record_vim_cmd()
    outpost.connect("box", "/srv/app")
    vim.cmd = real.cmd
    vim.fn.jobstop(job)
    eq(prepared, false)
    eq(ran, {})
    eq(notes[#notes]:find("a terminal is still running", 1, true) ~= nil, true)
end

T["external mode really closes the tunnel when the terminal exits"] = function()
    -- the real ssh.close this time: it runs from a process-exit callback, where
    -- Neovim forbids waiting on another process unless the work is deferred
    reset_outpost()
    outpost = require("outpost")
    local messages = {}
    require("outpost.util").notify = function(msg)
        table.insert(messages, msg)
    end
    local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
    local saved = vim.env.PATH
    vim.env.PATH = vim.fs.joinpath(root, "tests", "fake-ssh") .. ":" .. saved
    local sock = vim.fn.tempname()
    vim.fn.writefile({}, sock)
    outpost.setup({ open = "external", terminal_cmd = { "sh", "-c", "exit 0", "term" } })
    outpost.external_min_seconds = 0
    outpost.prepare = function()
        return {
            host = "box",
            session = { name = "app-1", dir = "/srv/app", sock = "/r/app-1.sock" },
            tunnel = { host = "box", sock = sock, ctl = sock .. ".ctl" },
            link = "abc123",
        }
    end
    outpost.connect("box", "/srv/app")
    local gone = vim.wait(5000, function()
        return vim.uv.fs_stat(sock) == nil
    end, 20)
    vim.env.PATH = saved
    eq(gone, true) -- close ran to the end: it removes the local socket last
end

T["external mode leaves the tunnel alone when the terminal command returns at once"] = function()
    -- terminals that hand the window to an instance already running return
    -- immediately; the display is still there and needs its tunnel
    local marker = vim.fn.tempname()
    outpost.setup({ open = "external", terminal_cmd = { "sh", "-c", "echo started > " .. marker, "term" } })
    outpost.prepare = function()
        return conn()
    end
    outpost.connect("box", "/srv/app")
    vim.wait(3000, function()
        return vim.uv.fs_stat(marker) ~= nil
    end, 20)
    vim.wait(300)
    eq(closed, {})
end

T["external mode reports a terminal that cannot be started"] = function()
    outpost.setup({ open = "external", terminal_cmd = { "no-such-terminal-program" } })
    outpost.prepare = function()
        return conn()
    end
    outpost.connect("box", "/srv/app")
    eq(notes[#notes]:find("could not start no-such-terminal-program", 1, true) ~= nil, true)
    eq(closed, { conn().tunnel })
end

T["restart checks that this window can be handed over before it stops anything"] = function()
    local stopped = false
    remote.list = function()
        return { { name = "app-1", dir = "/srv/app" } }
    end
    remote.stop = function()
        stopped = true
        return true
    end
    outpost.open_mode = function()
        return "replace"
    end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "not saved" })
    outpost.restart("box", "app-1")
    vim.wait(100)
    eq(stopped, false)
    eq(notes[#notes]:find("save or discard your changes first", 1, true) ~= nil, true)
end

T["stop and restart say what a session would take with it, and leave it running"] = function()
    local forced = {}
    remote.list = function()
        return { { name = "app-1", dir = "/srv/app" } }
    end
    remote.stop = function(_, _, opts)
        table.insert(forced, opts and opts.force or false)
        if opts and opts.force then
            return true
        end
        return false, nil, { displays = 1, unsaved = { "src/a.lua", "b.txt" }, busy = { "claude" }, hung = false }
    end
    local connected = false
    outpost.connect = function()
        connected = true
    end

    outpost.stop("box", "app-1")
    eq(
        notes[#notes],
        "session app-1 was left running: a display is attached; unsaved changes in src/a.lua, b.txt; "
            .. "still running in its terminals: claude. `:Outpost stop! box app-1` stops it anyway."
    )
    outpost.restart("box", "app-1")
    eq(notes[#notes]:find("`:Outpost restart! box app-1` stops it anyway.", 1, true) ~= nil, true)
    eq(connected, false)

    outpost.stop("box", "app-1", { force = true })
    eq(notes[#notes], "stopped app-1 on box")
    outpost.restart("box", "app-1", { force = true })
    eq(connected, true)
    eq(forced, { false, false, true, true })
end

T["a session that does not answer is described as such"] = function()
    eq(
        remote.describe_block("app-1", { displays = 1, unsaved = {}, busy = {}, hung = true }, "X"),
        "session app-1 was left running: it is not responding, so what it holds cannot be checked; "
            .. "a display is attached (it may be waiting at a prompt there). X stops it anyway."
    )
    eq(
        remote.describe_block("app-1", { displays = 2, unsaved = {}, busy = {}, hung = false }, "X"),
        "session app-1 was left running: 2 displays are attached. X stops it anyway."
    )
end

T["reload syncs first, then reports which sessions took the new runtime"] = function()
    local steps = {}
    remote.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = true, has = {} }
    end
    require("outpost.sync").run = function()
        table.insert(steps, "sync")
        return true, "up to date"
    end
    remote.reload = function(_, name)
        table.insert(steps, "reload " .. tostring(name))
        return { "app-1" }, { "stuck-2" }
    end
    outpost.reload("box")
    eq(steps, { "sync", "reload nil" })
    eq({ notes[#notes - 1], notes[#notes] }, { "reloaded on box: app-1", "did not answer on box: stuck-2" })

    remote.reload = function()
        return {}, {}
    end
    outpost.reload("box", "gone-9")
    eq(notes[#notes], "no session gone-9 on box")
    remote.probe = function()
        return nil, "cannot reach box: timeout"
    end
    outpost.reload("box")
    eq(notes[#notes], "cannot reach box: timeout")
end

T["connecting says when unsaved changes were recovered"] = function()
    remote.probe = function()
        return { home = "/h", os = "Linux", arch = "x86_64", nvim = true, has = {} }
    end
    require("outpost.sync").run = function()
        return true, "up to date"
    end
    remote.start = function()
        return {
            name = "app-1",
            dir = "/srv/app",
            sock = "/r/a.sock",
            nvim = "/r/n",
            state = "started",
            restored = 3,
            recovered = 1,
        }
    end
    require("outpost.ssh").tunnel = function(host, sock)
        return { host = host, sock = sock, ctl = sock .. ".ctl" }
    end
    require("outpost.util").system = function()
        return { code = 0, stdout = "", stderr = "" }
    end
    assert(outpost.prepare("box", "/srv/app"))
    eq(notes[#notes], "recovered unsaved changes in 1 file from before it stopped; they are not saved yet")
end

T["connecting shows at once what it is doing, and how it ended"] = function()
    -- a UI is attached in real use; here the line is drawn all the same
    local util = require("outpost.util")
    local real_uis = vim.api.nvim_list_uis
    vim.api.nvim_list_uis = function()
        return { {} }
    end
    local function line()
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_config(win).relative ~= "" then
                return vim.trim(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1])
            end
        end
    end
    local co
    outpost.prepare = function(_, _, opts)
        opts.progress:step("opening the session")
        co = coroutine.running()
        coroutine.yield()
        return nil, "cannot reach box: timeout"
    end
    outpost.connect("box", "/srv/app")
    -- before anything has answered: the spinner and the step
    eq(line():match("^%S+ box: opening the session$") ~= nil, true)
    vim.wait(2300)
    eq(line():match("^%S+ box: opening the session %(2s%)$") ~= nil, true) -- the time, once it takes a while
    util.resume(co)
    eq(line(), "✗ box: cannot reach box: timeout")
    eq(notes[#notes], "cannot reach box: timeout")

    local p = util.progress("box")
    p:step("x")
    p:done("attached to app-1")
    eq(line(), "✓ box: attached to app-1")
    p:close()
    vim.api.nvim_list_uis = real_uis
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
            vim.api.nvim_win_close(win, true)
        end
    end
end

T["without a UI each step goes to stderr"] = function()
    local res = vim.system({
        vim.v.progpath,
        "--clean",
        "-l",
        "-",
    }, {
        text = true,
        stdin = ("vim.opt.rtp:prepend(%q) local p = require('outpost.util').progress('box') p:step('connecting') p:step('opening the session') p:done('ok')"):format(
            vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
        ),
    }):wait(10000)
    eq(res.stderr, "outpost: box: connecting\noutpost: box: opening the session\n")
end

T["handing the window over leaves a record for outpost-nvim"] = function()
    outpost.open_mode = function()
        return "replace"
    end
    outpost.prepare = function()
        return conn()
    end
    -- the launcher names the record after itself, the parent of this Neovim
    local record = vim.fn.tempname() .. "-handover-" .. vim.uv.os_getppid()
    vim.env.OUTPOST_HANDOVER = record
    local ran = {}
    vim.cmd = setmetatable({}, {
        __call = function(_, command)
            table.insert(ran, command)
        end,
        __index = real.cmd,
    })
    outpost.connect("box", "/srv/app")
    vim.cmd = real.cmd
    eq(ran, { "connect! /run/l.sock" })
    eq(vim.fn.readfile(record), { "box\tapp-1\t/srv/app\tabc123\t/run/l.sock.ctl" })

    -- when the hand-over itself fails, this Neovim goes on and the record goes
    os.remove(record)
    vim.cmd = setmetatable({}, {
        __call = function(_, command)
            if command:match("^connect!") then
                error("E5555: no such server")
            end
        end,
        __index = real.cmd,
    })
    outpost.connect("box", "/srv/app")
    vim.cmd = real.cmd
    vim.env.OUTPOST_HANDOVER = nil
    eq(vim.uv.fs_stat(record), nil)
    eq(notes[#notes]:find("could not hand the window over", 1, true) ~= nil, true)
    eq(#closed, 1)
end

T["a record meant for another Neovim is left alone"] = function()
    -- inherited: a Neovim started from a terminal inside the launcher's one
    outpost.open_mode = function()
        return "replace"
    end
    outpost.prepare = function()
        return conn()
    end
    local record = vim.fn.tempname() .. "-handover-1"
    vim.env.OUTPOST_HANDOVER = record
    vim.cmd = setmetatable({}, {
        __call = function() end,
        __index = real.cmd,
    })
    outpost.connect("box", "/srv/app")
    vim.cmd = real.cmd
    vim.env.OUTPOST_HANDOVER = nil
    eq(vim.uv.fs_stat(record), nil)
end

T["an error while connecting ends the progress line too"] = function()
    local real_uis = vim.api.nvim_list_uis
    vim.api.nvim_list_uis = function()
        return { {} }
    end
    remote.probe = function()
        error("something unexpected")
    end
    outpost.connect("box", "/srv/app")
    local line
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
            line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, 1, false)[1]
            vim.api.nvim_win_close(win, true)
        end
    end
    vim.api.nvim_list_uis = real_uis
    eq(line:find("✗ box:", 1, true) ~= nil and line:find("something unexpected", 1, true) ~= nil, true)
    eq(notes[#notes]:find("something unexpected", 1, true) ~= nil, true)
end

T["browse does not hold the editor up while the host answers"] = function()
    remote.home = function()
        local co = coroutine.running()
        vim.defer_fn(function()
            coroutine.resume(co)
        end, 500)
        coroutine.yield()
        return "/home/u"
    end
    remote.dirs = function()
        return { "/home/u/proj/" }
    end
    local offered
    vim.ui.select = function(items, opts)
        offered = { opts.prompt, #items }
    end
    local t = vim.uv.hrtime()
    outpost.browse("box")
    eq((vim.uv.hrtime() - t) / 1e6 < 100, true) -- back at once
    eq(offered, nil)
    vim.wait(3000, function()
        return offered ~= nil
    end, 10)
    eq(offered, { "box:/home/u/", 3 })

    remote.home = function()
        return ""
    end
    offered = nil
    outpost.browse("box")
    vim.wait(200)
    eq(offered, nil)
    eq(notes[#notes], "cannot reach box")
end

T["the launcher is recognised whether it started this Neovim or its terminal half"] = function()
    -- a real `nvim` in a terminal is two processes: the editor (where outpost
    -- runs) is the child of the one the launcher started
    local launcher = vim.uv.os_getpid()
    local probe = vim.fn.tempname()
    local script = ("vim.opt.rtp:prepend(%q) io.open(%q, 'w'):write(tostring(require('outpost')._launched_by(%d))) vim.cmd('qa!')"):format(
        vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2)))),
        probe,
        launcher
    )
    -- directly: this Neovim is the parent
    vim.system({ vim.v.progpath, "--clean", "--headless", "-c", "lua " .. script }):wait(10000)
    eq(vim.fn.readfile(probe), { "true" })
    -- the way a terminal runs it: a TUI whose editor child does the work
    os.remove(probe)
    local job = vim.fn.jobstart({ vim.v.progpath, "--clean", "-c", "lua " .. script }, { pty = true })
    vim.wait(10000, function()
        return vim.uv.fs_stat(probe) ~= nil and #vim.fn.readfile(probe) > 0
    end, 50)
    vim.fn.jobstop(job)
    eq(vim.fn.readfile(probe), { "true" })
    -- anyone further away is not the launcher
    eq(require("outpost")._launched_by(1), false)
    eq(require("outpost")._launched_by(nil), false)
end

return T
