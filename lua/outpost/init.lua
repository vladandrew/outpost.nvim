---outpost.nvim: your Neovim, running on a remote machine.
---
---The editor (config, plugins, language servers, terminals) runs on the host as
---a headless Neovim; the local Neovim attaches to it as the display through an
---ssh-forwarded socket.

local config = require("outpost.config")
local remote = require("outpost.remote")
local ssh = require("outpost.ssh")
local sync = require("outpost.sync")
local util = require("outpost.util")

local M = {}

---@param opts? outpost.UserConfig
function M.setup(opts)
    config.setup(opts)
end

local counter = 0

---Error returned by prepare() when the session to reattach to is gone.
M.SESSION_ENDED = "the session has ended"

---@class outpost.Connection
---@field host string
---@field session outpost.Session
---@field tunnel outpost.Tunnel
---@field link string Id of the link on the host this display's tunnel ends at.
---@field synced? string What was copied to the host on the way, if anything.

---Provision the host if needed, start or find the session for `dir`, and open
---the tunnel. Blocks when called outside a coroutine (see util.async).
---@param host string
---@param dir? string Remote directory (default: the remote home).
---@param opts? { force_sync?: boolean, session?: string, reattach?: string, link?: string, progress?: outpost.Progress }
---  `progress`: where to say what is happening (default: a new one, closed at the end).
---  `session`: attach to the running session with this name, wherever it is
---  by now; if it is no longer running, start one for `dir` as usual.
---  `reattach`: the same, but only connect if it is still running (used when
---  reconnecting: a session that ended must not be started anew).
---  `link`: reuse this link id; a display that reconnects with its old one
---  returns to the session it was last showing, even after switching.
---@return outpost.Connection? conn, string? err
function M.prepare(host, dir, opts)
    opts = opts or {}
    local progress = opts.progress or util.progress(host)
    local own = opts.progress == nil
    -- an error raised on the way must not leave the progress line spinning
    local ok, conn, err = pcall(M._prepare, host, dir, opts, progress)
    if not ok then
        conn, err = nil, ("connecting to %s failed: %s"):format(host, tostring(conn))
    end
    if own then
        progress:close()
    end
    return conn, err
end

---@param host string
---@param dir? string
---@param opts { force_sync?: boolean, session?: string, reattach?: string, link?: string }
---@param progress outpost.Progress
---@return outpost.Connection? conn, string? err
function M._prepare(host, dir, opts, progress)
    progress:step("connecting")
    local probe, err = remote.probe(host)
    if not probe then
        return nil, err
    end

    if not probe.nvim then
        progress:step(("installing Neovim %s (first time on this host)"):format(config.nvim_version()))
        local ok, ierr = remote.install_nvim(host, probe)
        if not ok then
            return nil, ierr
        end
    end

    progress:step("checking your setup")
    local ok, note = sync.run(host, probe, opts.force_sync, progress)
    if not ok then
        return nil, note
    end
    -- Not as a message: one wider than the screen would stop Neovim at "Press
    -- ENTER" in the middle of connecting. The progress line says it instead.
    local synced = note ~= "up to date" and note or nil
    if synced then
        progress:step("copied your setup to the host")
    end

    -- The tunnel ends at a link on the host, not at the session itself, so the
    -- display can be moved to another session there (see remote/outpost.lua).
    counter = counter + 1
    local link = opts.link
        or vim.fn.sha256(("%s\n%d\n%d\n%d"):format(host, vim.fn.getpid(), counter, vim.uv.hrtime())):sub(1, 12)
    progress:step(opts.reattach and ("finding session " .. opts.reattach) or "opening the session")
    local session, serr = remote.start(host, dir or "~", {
        name = opts.reattach or opts.session,
        link = link,
        reattach = opts.reattach ~= nil,
    })
    if not session then
        return nil, serr == remote.ENDED and M.SESSION_ENDED or serr
    end

    progress:step("opening the tunnel")
    ssh.sweep()
    local sock = vim.fs.joinpath(ssh.run_dir(), ("%s-%d-%d.sock"):format(link:sub(1, 10), vim.fn.getpid(), counter))
    local tunnel, terr = ssh.tunnel(host, sock, session)
    if not tunnel then
        return nil, "could not open the ssh tunnel: " .. (terr or "")
    end
    if session.link then
        -- tell the session how this display reaches it; older sessions do not
        -- know the call, and then switching from inside is simply unavailable
        util.system({
            vim.v.progpath,
            "--server",
            sock,
            "--remote-expr",
            -- the host by the name used here, for the session to show (a
            -- status line): the machine's own name is often something else
            ("luaeval('OutpostClient and OutpostClient(_A[1], _A[2], _A[3])', [%s, %s, %s])"):format(
                vim.fn.string(session.link),
                vim.fn.string(sock),
                vim.fn.string(host)
            ),
            -- with a time limit: a session waiting at a prompt answers nothing
            -- until someone at its display deals with the prompt
        }, { timeout = 5000 })
    end
    M._start_helper(tunnel, session)
    M.remember(host, session.dir)
    -- What to say about the session. In the default mode this Neovim is gone
    -- by the time the session shows, so it is said there, once the display
    -- has attached; here only when the session cannot be told.
    local notices = {} ---@type { [1]: string, [2]: integer }[]
    local INFO, WARN = vim.log.levels.INFO, vim.log.levels.WARN
    local function say(text, level)
        table.insert(notices, { text, level })
    end
    if session.stale then
        say(
            ("session %s still runs the setup from before the last sync; `:Outpost restart %s %s` applies the new one"):format(
                session.name,
                host,
                session.name
            ),
            WARN
        )
    end
    say(
        ("%s session %s (%s)"):format(
            session.state == "started" and "started" or "reattached to",
            session.name,
            session.dir
        ),
        INFO
    )
    if session.state == "started" and (session.restored or 0) > 0 then
        say(("restored the layout of its last run (%d files)"):format(session.restored), INFO)
    end
    if session.state == "started" and (session.recovered or 0) > 0 then
        say(
            ("recovered unsaved changes in %d file%s from before it stopped; they are not saved yet"):format(
                session.recovered,
                session.recovered == 1 and "" or "s"
            ),
            WARN
        )
    end
    if session.hung then
        -- it cannot show anything; said here, while this Neovim is still up
        util.notify(
            ("session %s is not responding; if it stays that way, `:Outpost stop! %s %s` ends it (its layout is kept)"):format(
                session.name,
                host,
                session.name
            ),
            WARN
        )
    elseif not M._tell_session(sock, notices) then
        for _, n in ipairs(notices) do
            util.notify(n[1], n[2])
        end
    end
    return { host = host, session = session, tunnel = tunnel, link = link, synced = synced }
end

---Start the helper that lets the session paste from this machine's clipboard
---and open web links here (scripts/agent.lua), and give the tunnel the way
---back to it. Nothing depends on this working.
---@param tunnel outpost.Tunnel
---@param session outpost.Session
function M._start_helper(tunnel, session)
    local allowed = {}
    if config.options.local_clipboard then
        table.insert(allowed, "clipboard")
    end
    if config.options.local_open then
        table.insert(allowed, "open")
    end
    if #allowed == 0 or not session.link then
        return
    end
    local here = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
    local sock = tunnel.sock .. ".back"
    local cmd = { vim.v.progpath, "-l", vim.fs.joinpath(here, "scripts", "agent.lua"), sock, tunnel.ctl }
    vim.list_extend(cmd, allowed)
    -- detached: it outlives this Neovim, which exits when it hands its window
    -- over, and ends by itself when the tunnel does
    local ok = pcall(vim.system, cmd, { detach = true, stdout = false, stderr = false })
    if not ok then
        return
    end
    local listening = vim.wait(2000, function()
        return vim.uv.fs_stat(sock) ~= nil
    end, 20)
    if listening then
        ssh.back(tunnel, session.link .. ".back", sock)
    end
end

---Hand notices to the session, which shows them once a display attaches.
---False when it cannot take them (an older outpost, or no answer).
---@param sock string
---@param notices { [1]: string, [2]: integer }[]
---@return boolean
function M._tell_session(sock, notices)
    if #notices == 0 then
        return true
    end
    local res = util.system({
        vim.v.progpath,
        "--server",
        sock,
        "--remote-expr",
        ("luaeval('OutpostTell and OutpostTell(_A) or 0', %s)"):format(vim.fn.string(notices)),
    }, { timeout = 3000 })
    return res.code == 0 and vim.trim(res.stdout) == "1"
end

---Command line that shows a connection in a terminal.
---@param conn outpost.Connection
---@return string[]
function M.ui_cmd(conn)
    return { vim.v.progpath, "--remote-ui", "--server", conn.tunnel.sock }
end

---How to show a connection here: the configured mode, or "tab" when this
---Neovim cannot hand its window over.
---@return "replace"|"tab"|"external"
function M.open_mode()
    local mode = config.options.open
    if mode == "replace" and (vim.fn.exists(":connect") ~= 2 or #vim.api.nvim_list_uis() == 0) then
        return "tab"
    end
    return mode
end

---Buffers with unsaved changes (they would be lost when this window is handed
---to the remote session).
---@return string[]
local function unsaved()
    local names = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and vim.bo[buf].buftype == "" then
            local name = vim.api.nvim_buf_get_name(buf)
            table.insert(names, name ~= "" and vim.fn.fnamemodify(name, ":~:.") or "[No Name]")
        end
    end
    return names
end

---Local terminals that are in the middle of something: they would be killed
---together with the local Neovim. An idle shell does not count.
---@return string[] commands
local function busy_terminals()
    local out = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "terminal" then
            local chan = vim.bo[buf].channel
            local ok, pid = pcall(vim.fn.jobpid, chan)
            if ok and pid > 0 and vim.fn.jobwait({ chan }, 0)[1] == -1 then
                local proc = vim.api.nvim_get_proc(pid) or {}
                local idle_shell = proc.name == vim.fs.basename(vim.o.shell)
                    and #vim.api.nvim_get_proc_children(pid) == 0
                if not idle_shell then
                    table.insert(out, proc.name or "terminal")
                end
            end
        end
    end
    return out
end

---Why this window cannot be handed over right now (nil when it can).
---@return string?
local function handover_blocker()
    local names = unsaved()
    if #names > 0 then
        return "save or discard your changes first (this window becomes the remote session): "
            .. table.concat(names, ", ")
    end
    local busy = busy_terminals()
    if #busy > 0 then
        return "a terminal is still running ("
            .. table.concat(busy, ", ")
            .. "); it would be killed when this window becomes the remote session"
    end
end

---Whether this Neovim was started by the process with id `pid`. Neovim is two
---processes: the one in the terminal (started by the launcher), and the
---editor it runs as its child, where this code runs. So: the parent, or the
---parent's parent.
---@param pid? string|integer
---@return boolean
function M._launched_by(pid)
    pid = tonumber(pid)
    if not pid then
        return false
    end
    local parent = vim.uv.os_getppid()
    if parent == pid then
        return true
    end
    local ok, info = pcall(vim.api.nvim_get_proc, parent)
    return ok and type(info) == "table" and info.ppid == pid
end

---With `open = "external"`: a terminal command that ends sooner than this
---many seconds is taken to have passed the window on, not closed it.
M.external_min_seconds = 2

---Show a prepared connection.
---@param conn outpost.Connection
local function open(conn)
    local mode = M.open_mode()
    local cmd = M.ui_cmd(conn)

    if mode == "replace" then
        -- This window becomes the remote session and the local Neovim behind
        -- it exits (`!`). Checked before connecting, and again now: connecting
        -- takes a second or two, long enough to type something.
        local blocker = handover_blocker()
        if blocker then
            ssh.close(conn.tunnel)
            util.error(blocker)
            return
        end
        -- Started through bin/outpost-nvim: leave it what it needs to tell a
        -- lost connection from a deliberate close, and to reconnect then.
        -- It names the record after itself, so a record path inherited by a
        -- Neovim started further down (in a terminal of that one) is not used.
        local record = vim.env.OUTPOST_HANDOVER ---@type string?
        if record and not M._launched_by(record:match("handover%-(%d+)$")) then
            record = nil
        end
        if record and record ~= "" then
            pcall(vim.fn.writefile, {
                table.concat({ conn.host, conn.session.name, conn.session.dir, conn.link, conn.tunnel.ctl }, "\t"),
            }, record)
        end
        local ok, err = pcall(function()
            vim.cmd("connect! " .. vim.fn.fnameescape(conn.tunnel.sock))
        end)
        if not ok then
            if record and record ~= "" then
                os.remove(record) -- this Neovim goes on; nothing to come back to
            end
            ssh.close(conn.tunnel)
            util.error("could not hand the window over: " .. tostring(err))
        end
        return
    end

    if mode == "external" then
        local full = vim.list_extend(vim.deepcopy(config.options.terminal_cmd), cmd)
        local started = vim.uv.hrtime()
        local ok, err = pcall(vim.system, full, { detach = true }, function()
            -- A terminal that returns at once handed the window to an instance
            -- that was already running: the display is still there. Its tunnel
            -- closes by itself once the display leaves the session.
            if (vim.uv.hrtime() - started) / 1e9 < M.external_min_seconds then
                return
            end
            -- deferred: closing waits on ssh, which is not allowed in this callback
            vim.schedule(function()
                ssh.close(conn.tunnel)
            end)
        end)
        if not ok then
            ssh.close(conn.tunnel)
            util.error(("could not start %s: %s"):format(tostring(full[1]), tostring(err)))
        end
        return
    end

    vim.cmd.tabnew()
    M._show_in_window(conn, vim.api.nvim_get_current_win())
end

---Run the remote UI as a terminal job in `win`. When it exits because the
---connection was lost (its tunnel is gone), reconnect in the same window.
---@param conn outpost.Connection
---@param win integer
function M._show_in_window(conn, win)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(win, buf)
    local function drop()
        vim.schedule(function()
            if vim.api.nvim_buf_is_valid(buf) then
                vim.api.nvim_buf_delete(buf, { force = true })
            end
        end)
    end
    local on_exit = function()
        local lost = not ssh.alive(conn.tunnel)
        ssh.close(conn.tunnel)
        if not lost then
            drop() -- detached or quit on purpose
            return
        end
        util.notify(
            ("connection to %s lost; the session keeps running. Reconnecting..."):format(conn.host),
            vim.log.levels.WARN
        )
        M._reconnect(conn, function(new)
            if new and vim.api.nvim_win_is_valid(win) then
                M._show_in_window(new, win)
            end
            drop()
        end)
    end
    vim.api.nvim_win_call(win, function()
        local cmd = M.ui_cmd(conn)
        if vim.fn.has("nvim-0.11") == 1 then
            vim.fn.jobstart(cmd, { term = true, on_exit = on_exit })
        else
            vim.fn.termopen(cmd, { on_exit = on_exit }) ---@diagnostic disable-line: deprecated
        end
    end)
    pcall(vim.api.nvim_buf_set_name, buf, ("outpost://%s/%s"):format(conn.host, conn.session.name))
    if vim.api.nvim_get_current_win() == win then
        vim.cmd.startinsert()
    end
end

---Seconds to wait before each reconnection attempt (the last one repeats).
M.reconnect_delays = { 1, 2, 5, 10, 15 }
---Give up reconnecting after this many attempts.
M.reconnect_attempts = 60

---Reattach to a session whose connection was lost, retrying until it works,
---the session turns out to have ended, or the attempts run out.
---@param conn outpost.Connection
---@param done fun(new: outpost.Connection?)
function M._reconnect(conn, done)
    util.async(function()
        -- one line for the whole attempt to get back, kept up while waiting
        local progress = util.progress(conn.host)
        for attempt = 1, M.reconnect_attempts do
            local delay = M.reconnect_delays[math.min(attempt, #M.reconnect_delays)]
            local co = coroutine.running()
            progress:step(
                attempt == 1 and "connection lost; the session keeps running. Reconnecting..."
                    or ("still unreachable; trying again (attempt %d)"):format(attempt)
            )
            vim.defer_fn(function()
                util.resume(co)
            end, delay * 1000)
            coroutine.yield()
            local new, err = M.prepare(conn.host, conn.session.dir, {
                reattach = conn.session.name,
                link = conn.link,
                progress = progress,
            })
            if new then
                progress:done("reconnected")
                util.notify(("reconnected to %s"):format(conn.host))
                return done(new)
            end
            if err == M.SESSION_ENDED then
                progress:fail("the session has ended")
                util.notify(("session %s on %s has ended"):format(conn.session.name, conn.host), vim.log.levels.WARN)
                return done(nil)
            end
        end
        progress:fail("gave up reconnecting")
        util.error(("gave up reconnecting to %s; use :Outpost connect when the network is back"):format(conn.host))
        done(nil)
    end)
end

---Connect to a host and show the remote Neovim.
---@param host string
---@param dir? string
---@param opts? { force_sync?: boolean, session?: string, reattach?: string, link?: string }
function M.connect(host, dir, opts)
    if M.open_mode() == "replace" then
        local blocker = handover_blocker()
        if blocker then
            util.error(blocker)
            return
        end
    end
    -- at once, before anything is asked of the host
    local progress = util.progress(host)
    progress:step("connecting")
    util.async(function()
        local conn, err = M.prepare(host, dir, vim.tbl_extend("force", opts or {}, { progress = progress }))
        if not conn then
            if err == M.SESSION_ENDED and opts and opts.reattach then
                err = ("no session %s on %s"):format(opts.reattach, host)
            end
            progress:fail(err or "connection failed")
            util.error(err or "connection failed")
            return
        end
        if M.open_mode() == "replace" then
            -- this window is about to become the session
            progress:close()
        else
            progress:done(
                ("%s %s"):format(conn.session.state == "started" and "started" or "attached to", conn.session.name)
            )
        end
        open(conn)
    end)
end

-- Recent projects ---------------------------------------------------------

---@class outpost.Recent
---@field host string
---@field dir string

---@return string
local function recent_file()
    return vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-recent.json")
end

---Recently opened projects, newest first.
---@return outpost.Recent[]
function M.recent()
    local f = io.open(recent_file(), "r")
    if not f then
        return {}
    end
    local ok, data = pcall(vim.json.decode, f:read("*a"))
    f:close()
    return ok and type(data) == "table" and data or {}
end

---@param host string
---@param dir string
function M.remember(host, dir)
    local list = vim.tbl_filter(function(r)
        return not (r.host == host and r.dir == dir)
    end, M.recent())
    table.insert(list, 1, { host = host, dir = dir })
    while #list > 20 do
        table.remove(list)
    end
    local f = io.open(recent_file(), "w")
    if f then
        f:write(vim.json.encode(list))
        f:close()
    end
end

-- Interactive picking -------------------------------------------------------

---Browse directories on a host and connect to the chosen one.
---@param host string
---@param start? string Directory to start in (default: the remote home).
function M.browse(host, start)
    -- in the background: each step asks the host, which can take a moment
    util.async(function()
        local progress = util.progress(host, { delay = 300 })
        local function step(dir)
            progress:step("reading " .. dir)
            local children = remote.dirs(host, dir)
            progress:close()
            local items = { { label = "Open " .. dir, open = true } }
            if dir ~= "/" then
                local parent = vim.fs.dirname((dir:gsub("/$", "")))
                table.insert(items, { label = "../", dir = (parent:gsub("/*$", "/")) })
            end
            for _, child in ipairs(children) do
                table.insert(items, { label = child:sub(#dir + 1), dir = child })
            end
            vim.ui.select(items, {
                prompt = ("%s:%s"):format(host, dir),
                format_item = function(item)
                    return item.label
                end,
            }, function(choice)
                if not choice then
                    return
                end
                if choice.open then
                    M.connect(host, dir)
                else
                    util.async(function()
                        progress = util.progress(host, { delay = 300 })
                        step(choice.dir)
                    end)
                end
            end)
        end
        local dir = start or "~"
        if dir == "~" or dir:sub(1, 2) == "~/" then
            progress:step("finding the home folder")
            local home = remote.home(host)
            if home == "" then
                progress:fail("cannot reach " .. host)
                util.error(("cannot reach %s"):format(host))
                return
            end
            dir = (home:gsub("/$", "")) .. dir:sub(2)
        end
        step((dir:gsub("/*$", "/")))
    end)
end

local ask_host ---@type string? host the directory prompt is completing for

---Completion for the directory prompt (called by Neovim through v:lua).
---@param arglead string
---@return string[]
function M._complete_dir(arglead)
    return ask_host and remote.dirs(ask_host, arglead) or {}
end

---Ask for a directory on a host, with <Tab> completing remote directories,
---and connect to it.
---@param host string
function M.ask_dir(host)
    ask_host = host
    vim.ui.input({
        prompt = ("%s directory: "):format(host),
        -- not looked up first: the prompt shows at once, whatever the host
        -- is doing, and the host understands ~ itself
        default = "~/",
        completion = "customlist,v:lua.require'outpost'._complete_dir",
    }, function(input)
        if input and input ~= "" then
            M.connect(host, input)
        end
    end)
end

---Hosts whose running sessions the picker looks up: those of the most recent
---projects. Asking every host in ~/.ssh/config would make the picker slow.
M.pick_hosts = 3

---How long the picker waits for those hosts before it opens (ms). Over a
---connection that is still open they usually answer in time, and the menu shows
---what is running now; otherwise it opens with what was seen last time.
M.pick_wait = 300

---Sessions seen on each host the last time it was asked, kept between runs:
---the picker shows these at once instead of waiting for the hosts.
---@return string
local function known_file()
    return vim.fs.joinpath(vim.fn.stdpath("state"), "outpost-sessions.json")
end

---@return table<string, { time: integer, sessions: outpost.Session[] }>
function M._known_sessions()
    local f = io.open(known_file(), "r")
    if not f then
        return {}
    end
    local ok, data = pcall(vim.json.decode, f:read("*a"))
    f:close()
    return ok and type(data) == "table" and data or {}
end

---Ask hosts which sessions are running (all at once: one that is slow or
---unreachable does not hold up the others) and remember the answers. A host
---that cannot be reached keeps what was seen on it before.
---@param hosts string[]
function M._refresh_sessions(hosts)
    local found = {}
    local co, is_main = coroutine.running()
    local function ask(host)
        local sessions = remote.list(host, true)
        if sessions then
            found[host] = sessions
        end
    end
    if not co or is_main then
        for _, host in ipairs(hosts) do
            ask(host)
        end
    else
        local left, waiting = #hosts, false
        for _, host in ipairs(hosts) do
            util.async(function()
                ask(host)
                left = left - 1
                if left == 0 and waiting then
                    util.resume(co)
                end
            end)
        end
        if left > 0 then
            waiting = true
            coroutine.yield()
        end
    end
    if next(found) == nil then
        return
    end
    local known = M._known_sessions() -- read again: another Neovim may have written it
    for host, sessions in pairs(found) do
        known[host] = { time = os.time(), sessions = sessions }
    end
    local f = io.open(known_file(), "w")
    if f then
        f:write(vim.json.encode(known))
        f:close()
    end
end

---"3 h ago" and the like; nil for something seen just now.
---@param time integer
---@return string?
local function age(time)
    local s = os.time() - (tonumber(time) or 0)
    if s < 120 then
        return nil
    elseif s < 3600 then
        return ("%d min ago"):format(math.floor(s / 60))
    elseif s < 86400 then
        return ("%d h ago"):format(math.floor(s / 3600))
    end
    return ("%d d ago"):format(math.floor(s / 86400))
end

---Pick what to open: a running session to reattach to, a recent project, or
---a host to type a directory for. The recent hosts are asked which sessions
---are running; the menu waits a moment for the answer (`pick_wait`), and
---otherwise opens with the sessions seen last time while the hosts are still
---asked in the background. That also opens the ssh connection that connecting
---then reuses.
function M.pick()
    M._pick()
end

function M._pick()
    local recent = M.recent()
    local items, shown = {}, {}

    -- sessions on the hosts used most recently, as last seen
    local hosts = {}
    for _, r in ipairs(recent) do
        if not vim.tbl_contains(hosts, r.host) and #hosts < M.pick_hosts then
            table.insert(hosts, r.host)
        end
    end
    local fresh = false
    util.async(function()
        M._refresh_sessions(hosts)
        fresh = true
    end)
    if #hosts > 0 then
        vim.wait(M.pick_wait, function()
            return fresh
        end, 10)
    end
    local known = M._known_sessions()
    for _, host in ipairs(hosts) do
        local entry = known[host] or {}
        local ago = age(entry.time)
        for _, s in ipairs(entry.sessions or {}) do
            local state
            if ago then
                state = "was running " .. ago
            elseif s.hung then
                state = "not responding"
            else
                state = (s.uis or 0) > 0 and "running, attached elsewhere" or "running"
            end
            table.insert(items, {
                label = ("%s  %s  (%s%s)"):format(host, s.dir, state, (s.stale and not ago) and ", older setup" or ""),
                host = host,
                dir = s.dir,
                -- attach to exactly this one; if it has ended by now, a new
                -- session starts in its directory
                session = s.name,
            })
            shown[host .. "\0" .. s.dir] = true
        end
    end

    for _, r in ipairs(recent) do
        if not shown[r.host .. "\0" .. r.dir] then
            table.insert(items, { label = ("%s  %s"):format(r.host, r.dir), host = r.host, dir = r.dir })
        end
    end
    for _, host in ipairs(util.ssh_hosts()) do
        table.insert(items, { label = ("%s  (choose a directory...)"):format(host), host = host })
    end
    if #items == 0 then
        util.error("no hosts in ~/.ssh/config; use :Outpost connect {host} [dir]")
        return
    end
    vim.ui.select(items, {
        prompt = "Outpost: open",
        format_item = function(item)
            return item.label
        end,
    }, function(choice)
        if not choice then
            return
        end
        if choice.dir then
            M.connect(choice.host, choice.dir, choice.session and { session = choice.session } or nil)
        else
            -- scheduled: the select menu must be gone before the prompt opens
            vim.schedule(function()
                M.ask_dir(choice.host)
            end)
        end
    end)
end

-- Other commands --------------------------------------------------------------

---Sync the local setup to a host without connecting.
---@param host string
function M.sync(host)
    util.async(function()
        local probe, err = remote.probe(host)
        if not probe then
            util.error(err --[[@as string]])
            return
        end
        if not probe.nvim then
            util.notify(("installing Neovim %s on %s"):format(config.nvim_version(), host))
            local ok, ierr = remote.install_nvim(host, probe)
            if not ok then
                util.error(ierr --[[@as string]])
                return
            end
        end
        local ok, note = sync.run(host, probe, true)
        if ok then
            util.notify(("%s: %s"):format(host, note))
        else
            util.error(note --[[@as string]])
        end
    end)
end

---Show the sessions running on a host.
---@param host string
function M.list(host)
    util.async(function()
        local sessions, err = remote.list(host)
        if not sessions then
            util.error(err --[[@as string]])
            return
        end
        if #sessions == 0 then
            util.notify(("no sessions on %s"):format(host))
            return
        end
        local lines = { ("sessions on %s:"):format(host) }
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
            table.insert(
                lines,
                ("  %s  %s%s"):format(s.name, s.dir, #flags > 0 and ("  (" .. table.concat(flags, ", ") .. ")") or "")
            )
        end
        util.notify(table.concat(lines, "\n"))
    end)
end

---Attach to a running session by name.
---@param host string
---@param name string
function M.attach(host, name)
    M.connect(host, nil, { reattach = name })
end

---Restart a session so it loads the current setup, and connect to it. Its
---tabs, windows and open files come back; unsaved changes and terminals do
---not.
---@param host string
---@param name string
---@param opts? { force?: boolean } `force`: even with a display attached, unsaved changes or running programs.
function M.restart(host, name, opts)
    -- before anything is stopped: connecting again afterwards needs this window
    if M.open_mode() == "replace" then
        local blocker = handover_blocker()
        if blocker then
            util.error(blocker)
            return
        end
    end
    util.async(function()
        local sessions, err = remote.list(host)
        if not sessions then
            util.error(err --[[@as string]])
            return
        end
        local dir
        for _, s in ipairs(sessions) do
            if s.name == name then
                dir = s.dir
            end
        end
        if not dir then
            util.error(("no session %s on %s"):format(name, host))
            return
        end
        local stopped, serr, block = remote.stop(host, name, opts)
        if block then
            util.error(remote.describe_block(name, block, ("`:Outpost restart! %s %s`"):format(host, name)))
            return
        end
        if not stopped then
            util.error(serr or ("could not stop %s on %s"):format(name, host))
            return
        end
        M.connect(host, dir)
    end)
end

---Stop a session (the remote Neovim exits; unsaved changes are lost).
---@param host string
---@param name string
---@param opts? { force?: boolean } `force`: even with a display attached, unsaved changes or running programs.
function M.stop(host, name, opts)
    util.async(function()
        local stopped, serr, block = remote.stop(host, name, opts)
        if block then
            util.error(remote.describe_block(name, block, ("`:Outpost stop! %s %s`"):format(host, name)))
        elseif stopped then
            util.notify(("stopped %s on %s"):format(name, host))
        else
            util.notify(serr or ("no session %s on %s"):format(name, host), serr and vim.log.levels.ERROR or nil)
        end
    end)
end

---Load outpost's runtime again in the sessions on a host, after an update of
---outpost itself: the sessions and everything in them stay as they are.
---Changes to your own config still need a restart.
---@param host string
---@param name? string Only this session (default: all of them).
function M.reload(host, name)
    util.async(function()
        local probe, err = remote.probe(host)
        if not probe then
            util.error(err --[[@as string]])
            return
        end
        -- the newer runtime has to be on the host first
        local ok, note = sync.run(host, probe)
        if not ok then
            util.error(note --[[@as string]])
            return
        end
        local reloaded, failed = remote.reload(host, name)
        if not reloaded then
            util.error(failed --[[@as string]])
            return
        end
        ---@cast failed string[]
        if #reloaded == 0 and #failed == 0 then
            util.notify(name and ("no session %s on %s"):format(name, host) or ("no sessions on %s"):format(host))
            return
        end
        if #reloaded > 0 then
            util.notify(("reloaded on %s: %s"):format(host, table.concat(reloaded, ", ")))
        end
        if #failed > 0 then
            util.error(("did not answer on %s: %s"):format(host, table.concat(failed, ", ")))
        end
    end)
end

return M
