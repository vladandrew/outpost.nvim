-- Loaded by the remote (headless) Neovim before its config, through
-- `--cmd "luafile ..."`. Keep it small and dependency free: it runs on every
-- outpost session.

-- This file can be loaded again into a running session (`:Outpost reload`,
-- after outpost itself was updated): what the session learned since it
-- started is carried over, and nothing below may pile up on a second load.
local previous = vim.v.vim_did_enter == 1 and vim.g.outpost_session or nil

---@type table<string, any>
local session = {
    name = vim.env.OUTPOST_SESSION,
    root = vim.env.OUTPOST_ROOT,
    -- where the session was started; stays its identity after a :cd
    dir = vim.env.OUTPOST_DIR or (previous and previous.dir),
    -- which sync of the local setup this Neovim loaded its config from
    stamp = vim.env.OUTPOST_STAMP,
    -- set once startup (including restoring the layout) is finished
    ready = 0,
    -- files reopened from the previous run of this session
    restored = 0,
    -- files whose unsaved changes were recovered after the previous run died
    recovered = 0,
}
if previous then
    for _, key in ipairs({ "client", "clients", "host", "restored", "recovered", "stamp" }) do
        session[key] = previous[key]
    end
    -- This file is the one the last sync brought, so the session now runs the
    -- runtime that sync recorded (the second part of the stamp). The first
    -- part, your setup, stays as it was: a reload does not load your config.
    local f = session.root and io.open(session.root .. "/stamp", "r")
    if f then
        local runtime = (f:read("*a") or ""):match(":(%x+)%s*$")
        f:close()
        local setup = tostring(session.stamp or ""):match("^(%x+):")
        if runtime and setup then
            session.stamp = setup .. ":" .. runtime
        end
    end
end
vim.g.outpost_session = session

---Update one field of g:outpost_session (a copy is stored, so assign it back).
local function set(key, value)
    local s = vim.g.outpost_session or {}
    s[key] = value
    vim.g.outpost_session = s
end

-- Switching: a display reaches this session through a tunnel that ends at a
-- symlink on this host ("link"). Pointing that link at another session and
-- telling the display to connect again moves the display there, without a new
-- ssh connection. The local side registers the link and its own end of the
-- tunnel here after attaching.

---Show lines in the corner of the screen for a while. Not as messages: a
---message wider than the screen, or more than one, stops Neovim at a "Press
---ENTER" prompt, and a session waiting there answers nobody (stopping,
---listing and switching to it included) until someone presses a key.
---@param lines string[]
---@param warn boolean
function _G.OutpostToast(lines, warn)
    if #lines == 0 or #vim.api.nvim_list_uis() == 0 then
        return
    end
    local max = math.max(vim.o.columns - 6, 20)
    local width, height = 0, 0
    for _, l in ipairs(lines) do
        width = math.max(width, vim.fn.strdisplaywidth(l) + 2)
    end
    width = math.min(width, max)
    for _, l in ipairs(lines) do
        height = height + math.max(1, math.ceil((vim.fn.strdisplaywidth(l) + 2) / width))
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(
        buf,
        0,
        -1,
        false,
        vim.tbl_map(function(l)
            return " " .. l
        end, lines)
    )
    local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
        relative = "editor",
        anchor = "SE",
        row = math.max(vim.o.lines - vim.o.cmdheight - 1, 1),
        col = vim.o.columns,
        width = width,
        height = math.min(height, math.max(vim.o.lines - 4, 1)),
        style = "minimal",
        border = "rounded",
        focusable = false,
        zindex = 240,
        noautocmd = true,
    })
    if not ok then
        return
    end
    vim.wo[win].wrap = true
    local hl = warn and "DiagnosticWarn" or "Normal"
    vim.wo[win].winhighlight = ("NormalFloat:%s,FloatBorder:%s"):format(hl, warn and hl or "FloatBorder")
    vim.cmd.redraw()
    vim.defer_fn(function()
        if vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, true)
        end
    end, warn and 10000 or 4000)
end

---Notices from the machine that is connecting (layout restored, changes
---recovered, an older setup), shown once its display has attached: in the
---default mode the Neovim that connected is gone by then.
---@param list { [1]: string, [2]: integer }[]
---@return integer
function _G.OutpostTell(list)
    _G.OutpostPendingNotices = { time = vim.uv.now(), list = list }
    return 1
end

-- Which display (by its link) each attached UI is. A display registers right
-- before it attaches, so the UI that attaches next is that one.
_G.OutpostUiLinks = _G.OutpostUiLinks or {}
local ui_group = vim.api.nvim_create_augroup("outpost_ui", { clear = true })
vim.api.nvim_create_autocmd("UIEnter", {
    group = ui_group,
    callback = function()
        -- notices for this display, from the machine it connected from
        local notices = _G.OutpostPendingNotices
        if notices and vim.uv.now() - notices.time < 120000 then
            _G.OutpostPendingNotices = nil
            vim.defer_fn(function() -- after the display has drawn the screen
                local lines, warn = {}, false
                for _, n in ipairs(notices.list) do
                    table.insert(lines, "outpost: " .. tostring(n[1]))
                    warn = warn or (tonumber(n[2]) or 0) >= vim.log.levels.WARN
                end
                _G.OutpostToast(lines, warn)
            end, 300)
        end
        local chan = vim.v.event.chan
        local pending = _G.OutpostPendingLink
        if chan and chan > 0 and pending and vim.uv.now() - pending.time < 60000 then
            _G.OutpostUiLinks[chan] = pending.link
            _G.OutpostPendingLink = nil
        end
    end,
})
vim.api.nvim_create_autocmd("UILeave", {
    group = ui_group,
    callback = function()
        local chan = vim.v.event.chan
        if chan then
            _G.OutpostUiLinks[chan] = nil
        end
    end,
})

---Remember how the attached display reaches this host.
---@param link string symlink on this host the tunnel ends at
---@param sock string the tunnel's socket on the display's machine
---@param host? string the name the display knows this host by
function _G.OutpostClient(link, sock, host)
    -- The same display coming back (it reuses its link when it reconnects):
    -- the UI it had here came through a connection that is gone. After a
    -- suspend the host may not have noticed yet, and that UI would keep the
    -- session at its size, so it is let go now.
    for chan, l in pairs(_G.OutpostUiLinks) do
        if l == link then
            _G.OutpostUiLinks[chan] = nil
            for _, ui in ipairs(vim.api.nvim_list_uis()) do
                if ui.chan == chan then
                    pcall(vim.fn.chanclose, chan)
                end
            end
        end
    end
    -- the UI that attaches next is this display's
    _G.OutpostPendingLink = { link = link, time = vim.uv.now() }
    if type(host) == "string" and host ~= "" then
        set("host", host) -- g:outpost_session.host, for status lines
    end
    -- every display that registered, newest last: the newest may have left
    -- again while an older one is still attached
    local clients = vim.tbl_filter(function(c)
        return c.link ~= link
    end, (vim.g.outpost_session or {}).clients or {})
    table.insert(clients, { link = link, sock = sock })
    while #clients > 8 do
        table.remove(clients, 1)
    end
    set("clients", clients)
    set("client", { link = link, sock = sock })
    return true
end

---Whether the tunnel behind a link is still up. Its watcher (see WATCH in
---ssh.lua) writes its process id next to the link and ends with the tunnel.
---@param link string
---@return boolean
local function tunnel_up(link)
    local f = io.open(link .. ".watch", "r")
    if not f then
        return true -- a tunnel from before watchers left a record: trust it
    end
    local pid = (f:read("*l") or ""):match("^%d+$")
    f:close()
    local cmdline = pid and io.open(("/proc/%s/cmdline"):format(pid), "rb")
    if not cmdline then
        return false
    end
    local text = cmdline:read("*a") or ""
    cmdline:close()
    return text:find(link, 1, true) ~= nil -- process ids get reused
end

---The display to move when switching: the most recently registered one whose
---tunnel is still up. Telling a display that has left to connect elsewhere
---would send the one that is attached to an address it does not have.
---@return { link: string, sock: string }?
local function live_client()
    local me = vim.g.outpost_session or {}
    local clients = me.clients or (me.client and { me.client }) or {}
    for i = #clients, 1, -1 do
        local c = clients[i]
        if c.link and c.sock and tunnel_up(c.link) then
            return c
        end
    end
end

-- The way back: next to its link, a display's tunnel carries a second socket
-- (`<link>.back`) that leads to a small helper on the display's machine. It
-- answers two requests and nothing else: "paste" (the clipboard there) and
-- "open <url>" (open a web link there). See scripts/agent.lua.

---Ask the helper on the display's machine. Returns the body of its answer
---("" when there is none), or nil when it cannot be asked or refused.
---@param line string
---@return string?
local function local_request(line)
    local client = live_client()
    local path = client and (client.link .. ".back")
    if not path or not vim.uv.fs_stat(path) then
        return nil
    end
    local pipe = vim.uv.new_pipe(false)
    if not pipe then
        return nil
    end
    local chunks, done = {}, false
    pipe:connect(path, function(err)
        if err then
            done = true
            return
        end
        pipe:write(line .. "\n")
        pipe:read_start(function(rerr, data)
            if rerr or not data then
                done = true
            else
                chunks[#chunks + 1] = data
            end
        end)
    end)
    vim.wait(1500, function()
        return done
    end, 10)
    if not pipe:is_closing() then
        pipe:close()
    end
    return done and table.concat(chunks):match("^ok ?(.-)\n?$") or nil
end

---The clipboard of the display's machine, or nil when it cannot be read.
---@return string?
function _G.OutpostClipboardRead()
    local body = local_request("paste")
    if not body then
        return nil
    end
    local decoded, text = pcall(vim.base64.decode, body)
    return decoded and text or nil
end

-- Clipboard: the remote machine has no display. Yanks to + and * are sent to
-- the local terminal with OSC 52, which needs nvim_ui_send (Neovim 0.12):
-- before it, a headless Neovim could only write the sequence to its own
-- output, which here is the session's log. Pasting asks the helper on the
-- display's machine; without one it gives the last yank made here.
local has_osc52, osc52 = pcall(require, "vim.ui.clipboard.osc52")
if has_osc52 and vim.api.nvim_ui_send then
    local function paste()
        local text = _G.OutpostClipboardRead()
        if text then
            local lines = vim.split(text, "\n", { plain = true })
            if #lines > 1 and lines[#lines] == "" then
                table.remove(lines)
                return { lines, "V" }
            end
            return { lines, "v" }
        end
        return { vim.split(vim.fn.getreg('"'), "\n"), vim.fn.getregtype('"') }
    end
    vim.g.clipboard = {
        name = "outpost (OSC 52)",
        copy = { ["+"] = osc52.copy("+"), ["*"] = osc52.copy("*") },
        paste = { ["+"] = paste, ["*"] = paste },
    }
end

---Open a web link on the display's machine. False when that is not possible
---(not a web link, or no helper to ask).
---@param url any
---@return boolean
function _G.OutpostOpenLocal(url)
    if type(url) ~= "string" or not url:match("^https?://") or url:find("[%c%s]") then
        return false
    end
    return local_request("open " .. url) ~= nil
end

-- gx and anything else that goes through vim.ui.open
_G.OutpostRealOpen = _G.OutpostRealOpen or vim.ui.open
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.open = function(path, opt)
    if vim.in_fast_event() then
        -- waiting for the answer is not allowed here: ask on the main loop
        if type(path) == "string" and path:match("^https?://") then
            vim.schedule(function()
                if not _G.OutpostOpenLocal(path) then
                    _G.OutpostRealOpen(path, opt)
                end
            end)
            return {
                wait = function()
                    return { code = 0, signal = 0, stdout = "", stderr = "" }
                end,
            }
        end
        return _G.OutpostRealOpen(path, opt)
    end
    if _G.OutpostOpenLocal(path) then
        -- what callers expect back from a started program
        return {
            wait = function()
                return { code = 0, signal = 0, stdout = "", stderr = "" }
            end,
        }
    end
    return _G.OutpostRealOpen(path, opt)
end

-- Programs run inside the session (terminals, command-line tools that log in
-- through a browser) call xdg-open or $BROWSER: a small script, first on the
-- session's PATH, hands web links to this Neovim and everything else to the
-- host's own xdg-open.
if session.root then
    local opener = session.root .. "/bin/xdg-open"
    local script = {
        "#!/bin/sh",
        "# Written by outpost: web links opened in a session open on your own machine.",
        'case "$1" in',
        "    http://* | https://*)",
        '        if [ -n "$NVIM" ]; then',
        [[            u=$(printf '%s' "$1" | sed "s/'/''/g")]],
        -- with a time limit: called from something this Neovim is itself
        -- waiting for (system()), it could not answer
        '            t=""; command -v timeout >/dev/null 2>&1 && t="timeout 5"',
        ("            r=$($t %s --server \"$NVIM\" --remote-expr \"luaeval('OutpostOpenLocal(_A)', '$u')\" 2>/dev/null)"):format(
            vim.fn.shellescape(vim.v.progpath)
        ),
        '            [ "$r" = "true" ] && exit 0',
        "        fi",
        "        ;;",
        "esac",
        "# not a web link, or nobody to hand it to: the host's own xdg-open, if any",
        "IFS=:",
        "for d in $PATH; do",
        '    [ -x "$d/xdg-open" ] || continue',
        -- this very file, however its folder is spelled in PATH
        '    [ "$d/xdg-open" -ef "$0" ] && continue',
        '    exec "$d/xdg-open" "$@"',
        "done",
        "exit 3",
    }
    pcall(vim.fn.mkdir, session.root .. "/bin", "p")
    if pcall(vim.fn.writefile, script, opener) then
        vim.uv.fs_chmod(opener, 493) -- 0755
        if not vim.env.BROWSER or vim.env.BROWSER == "" then
            vim.env.BROWSER = opener
        end
    end
end

---Ask another session on this host something. Returns its answer (which may
---be false) and whether it answered at all. Goes through a separate process
---with a time limit: asked directly, a session that is stuck would hold this
---one up for as long as it is.
---@param sock string
---@param lua string Lua chunk run there; `...` are `args`.
---@param args? string[]
---@return any result, boolean answered
local function ask(sock, lua, args)
    if not vim.uv.fs_stat(sock) then
        return nil, false
    end
    local expr = ("luaeval('vim.json.encode({ assert(loadstring(_A[1]))(unpack(_A[2])) })', [%s, %s])"):format(
        vim.fn.string(lua),
        vim.fn.string(args or {})
    )
    local res = vim.system(
        { vim.v.progpath, "--server", sock, "--remote-expr", expr },
        { text = true, timeout = 2000, env = { NVIM = "" } }
    ):wait()
    if res.code ~= 0 then
        return nil, false
    end
    local decoded, list = pcall(vim.json.decode, res.stdout or "", { luanil = { object = true, array = true } })
    if not decoded or type(list) ~= "table" then
        return nil, false
    end
    return list[1], true
end

---The other sessions running on this host.
---@return { name: string, dir: string, uis: integer, sock: string }[]
function _G.OutpostSessions()
    local out = {}
    local me = vim.g.outpost_session or {}
    for _, sock in ipairs(vim.fn.glob(me.root .. "/run/*.sock", false, true)) do
        local name = vim.fn.fnamemodify(sock, ":t:r")
        if name ~= me.name then
            local info = ask(
                sock,
                "local s = vim.g.outpost_session or {} return { dir = s.dir or vim.fn.getcwd(-1, -1), uis = #vim.api.nvim_list_uis() }"
            )
            if info then
                table.insert(out, { name = name, dir = info.dir, uis = info.uis, sock = sock })
            end
        end
    end
    table.sort(out, function(a, b)
        return a.dir < b.dir
    end)
    return out
end

---Point this display's tunnel at another session. Returns the address the
---display has to connect to again (its own end of the tunnel), or nil and why.
---@param name string
---@return string? address, string? err
function _G.OutpostRetarget(name)
    local me = vim.g.outpost_session or {}
    local client = live_client()
    if not client then
        return nil, "this display cannot switch sessions from here; detach and use :Outpost on your machine"
    end
    local target = ("%s/run/%s.sock"):format(me.root, name)
    -- the target learns about the display too, so switching on works from there
    local told, answered =
        ask(target, "return OutpostClient and OutpostClient(...) or false", { client.link, client.sock, me.host or "" })
    if not answered then
        return nil, ("session %s does not answer"):format(name)
    end
    if not told then
        return nil, ("session %s runs an older outpost; restart it to switch to it"):format(name)
    end
    local tmp = client.link .. ".new"
    os.remove(tmp)
    local ok, err = vim.uv.fs_symlink(target, tmp)
    if not ok then
        return nil, "could not redirect the tunnel: " .. tostring(err)
    end
    vim.uv.fs_rename(tmp, client.link) -- atomic: the link always points somewhere valid
    return client.sock
end

---Move the display to another session on this host.
---@param name string
function _G.OutpostSwitch(name)
    if vim.fn.exists(":connect") ~= 2 then
        vim.notify("outpost: switching sessions needs Neovim 0.12 or newer", vim.log.levels.ERROR)
        return
    end
    local address, err = _G.OutpostRetarget(name)
    if not address then
        vim.notify("outpost: " .. err, vim.log.levels.ERROR)
        return
    end
    -- this session stays running; only the display leaves
    vim.cmd("connect " .. vim.fn.fnameescape(address))
end

---Name of the session for a directory. Must match what the local side
---computes when connecting to that directory (see START in remote.lua), so a
---session opened from here is found again from there.
---@param abs string absolute, resolved directory
---@return string
local function session_name(abs)
    -- as `basename | tr` on the local side: "/" has the base name "/"
    -- cut short like there too: the name ends up in a socket path
    local base = (abs == "/" and "_" or vim.fs.basename(abs):gsub("[^%w%._%-]", "_")):sub(1, 24)
    local sum = vim.system({ "cksum" }, { stdin = abs, text = true }):wait(5000)
    return ("%s-%s"):format(base, (sum.stdout or ""):match("^(%d+)") or "0")
end

---Start a session for a directory on this host, unless one is running.
---@param dir string
---@return string? name, string? err
function _G.OutpostStart(dir)
    local me = vim.g.outpost_session or {}
    local abs = vim.uv.fs_realpath(vim.fs.normalize(vim.fn.expand(dir)))
    if not abs or vim.fn.isdirectory(abs) ~= 1 then
        return nil, "no such directory: " .. dir
    end
    local name = session_name(abs)
    local sock = ("%s/run/%s.sock"):format(me.root, name)
    if ask(sock, "return 1") then
        return name -- already running
    end
    os.remove(sock)
    local stamp = ""
    local f = io.open(me.root .. "/stamp", "r")
    if f then
        stamp = f:read("*a") or ""
        f:close()
    end
    -- this takes a moment (the new session loads your config): say so
    vim.api.nvim_echo({ { ("outpost: starting a session for %s..."):format(abs) } }, false, {})
    vim.cmd.redraw()
    -- the same start as from the local side: detached from this Neovim, in the
    -- project directory, with this session's PATH and app name
    vim.fn.jobstart({
        "sh",
        "-c",
        'unset NVIM; cd "$1" || exit 1; d=""; command -v setsid >/dev/null 2>&1 && d=setsid; '
            .. 'exec nohup $d "$2" --headless --listen "$3" --cmd "luafile $4" >"$5" 2>&1 </dev/null',
        "sh",
        abs,
        vim.v.progpath,
        sock,
        me.root .. "/runtime/outpost.lua",
        ("%s/run/%s.log"):format(me.root, name),
    }, {
        detach = true,
        env = { OUTPOST_SESSION = name, OUTPOST_ROOT = me.root, OUTPOST_DIR = abs, OUTPOST_STAMP = stamp },
    })
    local up = vim.wait(15000, function()
        return ask(sock, "return (vim.g.outpost_session or {}).ready") == 1
    end, 200)
    if not up then
        return nil, ("the session for %s did not start"):format(abs)
    end
    return name
end

---Open a directory on this host as a session and move the display there.
---@param dir string
function _G.OutpostOpen(dir)
    if not live_client() then
        vim.notify(
            "outpost: this display cannot switch sessions from here; detach and use :Outpost on your machine",
            vim.log.levels.ERROR
        )
        return
    end
    local name, err = _G.OutpostStart(dir)
    if not name then
        vim.notify("outpost: " .. err, vim.log.levels.ERROR)
        return
    end
    if name == (vim.g.outpost_session or {}).name then
        vim.notify("outpost: that is this session", vim.log.levels.INFO)
        return
    end
    _G.OutpostSwitch(name)
end

---Ask for a directory on this host and open it.
local function ask_dir()
    vim.ui.input({
        prompt = "Outpost: open directory on this host: ",
        default = vim.fn.fnamemodify(vim.fn.getcwd(-1, -1), ":h") .. "/",
        completion = "dir",
    }, function(input)
        if input and input ~= "" then
            _G.OutpostOpen(input)
        end
    end)
end

---Pick another session on this host to switch to, or open a new directory.
function _G.OutpostPick()
    local items = _G.OutpostSessions() ---@type table[]
    table.insert(items, { open = true })
    vim.ui.select(items, {
        prompt = "Outpost: switch to",
        format_item = function(s)
            if s.open then
                return "Open another directory on this host..."
            end
            return ("%s  %s%s"):format(s.name, s.dir, s.uis > 0 and "  (attached elsewhere)" or "")
        end,
    }, function(choice)
        if not choice then
            return
        end
        if choice.open then
            vim.schedule(ask_dir) -- the menu must be gone before the prompt opens
        else
            _G.OutpostSwitch(choice.name)
        end
    end)
end

---Files with changes that are not saved (lost when the session is stopped).
---@return string[]
function _G.OutpostUnsaved()
    local names = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and vim.bo[buf].buftype == "" then
            local name = vim.api.nvim_buf_get_name(buf)
            table.insert(names, name ~= "" and vim.fn.fnamemodify(name, ":~:.") or "[No Name]")
        end
    end
    return names
end

---Programs running in the session's terminals (ended when it is stopped). A
---shell sitting at its prompt does not count.
---@return string[]
function _G.OutpostBusy()
    local out = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "terminal" then
            local chan = vim.bo[buf].channel
            local ok, pid = pcall(vim.fn.jobpid, chan)
            if ok and pid > 0 and vim.fn.jobwait({ chan }, 0)[1] == -1 then
                local proc = vim.api.nvim_get_proc(pid) or {}
                local children = vim.api.nvim_get_proc_children(pid)
                local idle_shell = proc.name == vim.fs.basename(vim.o.shell) and #children == 0
                if not idle_shell then
                    local child = children[1] and vim.api.nvim_get_proc(children[1]) or nil
                    table.insert(out, (child and child.name) or proc.name or "terminal")
                end
            end
        end
    end
    return out
end

---Load this file again (after outpost was updated on the host), keeping the
---session and everything in it. True, or the error.
---@return true|string
function _G.OutpostReload()
    local me = vim.g.outpost_session or {}
    local ok, err = pcall(dofile, tostring(me.root) .. "/runtime/outpost.lua")
    return ok and true or tostring(err)
end

---What `:Outpost` does inside a session. Also called by the plugin's own
---`:Outpost` when the plugin is installed on the host.
---@param fargs string[]
function _G.OutpostCommand(fargs)
    if fargs[1] == "switch" and fargs[2] then
        _G.OutpostSwitch(fargs[2])
    elseif fargs[1] == "open" and fargs[2] then
        _G.OutpostOpen(fargs[2])
    elseif fargs[1] == "open" then
        ask_dir()
    elseif fargs[1] == "reload" then
        local result = _G.OutpostReload()
        if result == true then
            vim.notify("outpost: reloaded (changes to your config still need `:Outpost restart`)")
        else
            vim.notify("outpost: reload failed: " .. tostring(result), vim.log.levels.ERROR)
        end
    elseif #fargs == 0 or fargs[1] == "switch" then
        _G.OutpostPick()
    else
        vim.notify(
            "outpost: inside a session `:Outpost [switch {session} | open {dir} | reload]` works; detach for the rest",
            vim.log.levels.WARN
        )
    end
end

---Completion for `:Outpost` inside a session.
---@param arglead string
---@param line string
---@return string[]
function _G.OutpostComplete(arglead, line)
    local words = {}
    for word in (line:gsub("\\ ", "\0")):gmatch("%S+") do
        table.insert(words, word)
    end
    if line:match("%s$") then
        table.insert(words, "")
    end
    if #words == 2 then
        return vim.tbl_filter(function(c)
            return vim.startswith(c, arglead)
        end, { "open", "reload", "switch" })
    end
    if words[2] == "open" then
        -- spaces escaped the way the command line wants them, and back
        local dirs = vim.fn.getcompletion((arglead:gsub("\\ ", " ")), "dir")
        return vim.tbl_map(function(d)
            return (d:gsub(" ", "\\ "))
        end, dirs)
    end
    return vim.tbl_filter(
        function(n)
            return vim.startswith(n, arglead)
        end,
        vim.tbl_map(function(s)
            return s.name
        end, _G.OutpostSessions())
    )
end

-- Inside a session, :Outpost switches between the sessions on this host. (On
-- your own machine the same command comes from the plugin and does more.)
local COMMAND_DESC = "Switch to, or open, another outpost session on this host"
local function define_command()
    local existing = vim.api.nvim_get_commands({}).Outpost
    if existing and existing.definition ~= COMMAND_DESC then
        return -- the plugin's own :Outpost; it hands over to OutpostCommand
    end
    vim.api.nvim_create_user_command("Outpost", function(cmd)
        _G.OutpostCommand(cmd.fargs)
    end, {
        nargs = "*",
        desc = COMMAND_DESC,
        complete = function(arglead, line)
            return _G.OutpostComplete(arglead, line)
        end,
    })
end
if vim.v.vim_did_enter == 1 then
    define_command() -- loaded into a session that is already running
else
    -- after the config: a plugin providing :Outpost itself takes precedence
    vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = define_command })
end

-- Layout: tabs, windows, open files and the working directory are written to
-- a session file whenever they change. If this Neovim dies (killed, reboot,
-- out of memory) or is restarted, the next session for the same project loads
-- it. Terminals are not restored (their programs are gone), and neither are
-- plugin side panels.
if not (session.name and session.root) then
    return
end

-- What the host-side scripts need to know about this session without asking
-- it: its process id (to end it when it is stuck) and where it was started.
local pid_file = ("%s/run/%s.pid"):format(session.root, session.name)
pcall(vim.fn.mkdir, vim.fs.dirname(pid_file), "p")
pcall(vim.fn.writefile, { tostring(vim.fn.getpid()), session.dir or "" }, pid_file)
vim.uv.fs_chmod(pid_file, 384) -- 0600

local file = ("%s/sessions/%s.vim"):format(session.root, session.name)
local saving_enabled = false -- off until startup has decided about restoring
local pending ---@type uv.uv_timer_t?

---Write the layout now.
function _G.OutpostSaveLayout()
    if not saving_enabled then
        return false
    end
    -- private: Neovim runs this file when the session starts again
    vim.fn.mkdir(vim.fs.dirname(file), "p")
    vim.uv.fs_chmod(vim.fs.dirname(file), 448) -- 0700
    local saved = vim.o.sessionoptions
    vim.o.sessionoptions = "buffers,curdir,tabpages,winsize,folds,help"
    local tmp = file .. ".tmp"
    local wrote = pcall(vim.api.nvim_command, "silent! mksession! " .. vim.fn.fnameescape(tmp))
    vim.o.sessionoptions = saved
    if wrote and vim.uv.fs_stat(tmp) then
        vim.uv.fs_chmod(tmp, 384) -- 0600
        vim.uv.fs_rename(tmp, file) -- atomic: a kill never leaves half a file
        return true
    end
    return false
end

local function save_soon()
    if pending or not saving_enabled then
        return
    end
    pending = vim.defer_fn(function()
        pending = nil
        _G.OutpostSaveLayout()
    end, 2000)
end

local group = vim.api.nvim_create_augroup("outpost_layout", { clear = true })
vim.api.nvim_create_autocmd(
    { "BufAdd", "BufDelete", "BufWinEnter", "TabNew", "TabClosed", "WinNew", "WinClosed", "DirChanged" },
    { group = group, callback = save_soon }
)
vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
        _G.OutpostSaveLayout()
        os.remove(pid_file)
    end,
})
-- cursor positions and window sizes change without any of the events above
if _G.OutpostTicker and not _G.OutpostTicker:is_closing() then
    _G.OutpostTicker:close() -- from an earlier load of this file
end
_G.OutpostTicker = assert(vim.uv.new_timer())
_G.OutpostTicker:start(
    60000,
    60000,
    vim.schedule_wrap(function()
        _G.OutpostSaveLayout()
    end)
)

---After the layout is back: for every restored file, look for the swap file
---the previous Neovim left when it died, and bring its unsaved changes back
---into the buffer (which is then marked as modified, to be saved or dropped).
---@return integer files Files that got unsaved changes back.
local function recover_unsaved()
    local recovered = 0
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].buflisted and vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= "" then
            pcall(vim.fn.bufload, buf)
            local current = vim.fn.swapname(buf)
            if current ~= "" then
                local dir = vim.fs.dirname(current)
                local stem = (vim.fs.basename(current):gsub("%.sw.$", ""))
                local leftovers = {}
                for name in vim.fs.dir(dir) do
                    local full = dir .. "/" .. name
                    if full ~= current and name:sub(1, #stem) == stem and name:sub(#stem + 1):match("^%.sw.$") then
                        table.insert(leftovers, full)
                    end
                end
                for _, swap in ipairs(leftovers) do
                    local info = vim.fn.swapinfo(swap)
                    local pid = tonumber(info.pid) or 0
                    -- still in use by another Neovim: not ours to touch
                    local in_use = pid > 0 and pid ~= vim.fn.getpid() and vim.uv.kill(pid, 0) == 0
                    if not info.error and not in_use then
                        local done = true
                        if info.dirty == 1 then
                            -- Recovered in a buffer of its own and copied over:
                            -- :recover renames the buffer it runs in to what the
                            -- swap file recorded, and marks it as not edited.
                            local failed, lines = true, nil
                            local scratch = vim.api.nvim_create_buf(false, false)
                            pcall(vim.api.nvim_buf_call, scratch, function()
                                vim.v.errmsg = ""
                                vim.cmd("silent! recover " .. vim.fn.fnameescape(swap))
                                failed = vim.v.errmsg ~= ""
                                lines = vim.api.nvim_buf_get_lines(scratch, 0, -1, false)
                            end)
                            pcall(vim.api.nvim_buf_delete, scratch, { force = true })
                            done = not failed and lines ~= nil
                            if
                                done
                                and lines
                                and not vim.deep_equal(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
                            then
                                vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
                                -- into this run's own swap file before the old one goes
                                pcall(vim.api.nvim_buf_call, buf, function()
                                    vim.cmd("silent! preserve")
                                end)
                                recovered = recovered + 1
                            end
                        end
                        -- kept when recovering failed: it is the only copy
                        if done then
                            os.remove(swap)
                        end
                    end
                end
            end
        end
    end
    return recovered
end

local function finish_startup()
    local restore = vim.env.OUTPOST_RESTORE ~= "0" and vim.fn.argc() == 0 and vim.uv.fs_stat(file) ~= nil
    if restore then
        -- "A": do not stop at the swap-file question for files that were open
        -- when the previous Neovim died; nothing can answer it here
        local shortmess = vim.o.shortmess
        vim.opt.shortmess:append("A")
        pcall(vim.api.nvim_command, "silent! source " .. vim.fn.fnameescape(file))
        vim.o.shortmess = shortmess
        local count = 0
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if vim.bo[buf].buflisted and vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) ~= "" then
                count = count + 1
            end
        end
        set("restored", count)
        local ok, recovered = pcall(recover_unsaved)
        set("recovered", ok and recovered or 0)
    end
    saving_enabled = true
    set("ready", 1)
end

if vim.v.vim_did_enter == 1 then
    -- loaded into a session that is already running: nothing to restore
    saving_enabled = true
    set("ready", 1)
else
    vim.api.nvim_create_autocmd("VimEnter", {
        group = group,
        once = true,
        callback = function()
            -- after the config and plugins have settled
            vim.schedule(finish_startup)
        end,
    })
end
