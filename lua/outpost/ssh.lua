local config = require("outpost.config")
local util = require("outpost.util")

local M = {}

---Directory for local sockets. It must outlive this Neovim process (the shell
---command prepares the tunnel in one process and shows the UI in another), so
---it is not stdpath("run"): without XDG_RUNTIME_DIR that is a private
---temporary directory, removed when the process exits. Paths stay short:
---Unix sockets cap at about 108 bytes.
---@return string
function M.run_dir()
    local dir
    if vim.env.XDG_RUNTIME_DIR and vim.env.XDG_RUNTIME_DIR ~= "" then
        dir = vim.fs.joinpath(vim.env.XDG_RUNTIME_DIR, "outpost")
    else
        dir = vim.fs.joinpath(vim.uv.os_tmpdir(), "outpost-" .. vim.uv.getuid())
    end
    vim.fn.mkdir(dir, "p", "0700")
    local st = vim.uv.fs_stat(dir)
    if not st or st.uid ~= vim.uv.getuid() then
        -- someone else's directory under a shared /tmp: do not put sockets there
        error(("outpost: %s is not a directory owned by you"):format(dir))
    end
    return dir
end

---Why a host name cannot be used (nil when it can). ssh would read a name
---that starts with a dash as an option, and options can run commands.
---@param host any
---@return string? err
function M.check_host(host)
    if type(host) ~= "string" or host == "" or host:sub(1, 1) == "-" or host:find("[%s%c]") then
        return "invalid host name: " .. vim.inspect(host)
    end
end

-- A link that went silent is noticed after about 15 seconds instead of
-- hanging until the system gives up on it (which can take many minutes).
M.keepalive = { "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3" }

---ssh argv prefix with the configured options.
---@param extra? string[]
---@return string[]
function M.base(extra)
    local cmd = { "ssh" }
    vim.list_extend(cmd, config.options.ssh_options)
    if config.options.ssh_multiplex then
        -- one shared connection per host: later calls (completion, sync) are instant
        vim.list_extend(cmd, {
            "-o",
            "ControlMaster=auto",
            "-o",
            "ControlPath=" .. vim.fs.joinpath(M.run_dir(), "mux-%C"),
            "-o",
            "ControlPersist=120",
        })
        vim.list_extend(cmd, M.keepalive)
    end
    vim.list_extend(cmd, extra or {})
    return cmd
end

---The same options as one string, for rsync's `-e`.
---@return string
function M.rsh()
    local parts = {}
    for _, a in ipairs(M.base()) do
        table.insert(parts, util.shellquote(a))
    end
    return table.concat(parts, " ")
end

---Run a POSIX sh script on the host. The script travels on stdin, so it works
---whatever the remote login shell is (bash, fish, zsh, ...).
---@param host string
---@param script string
---@param vars? table<string, string> Shell variables defined before the script.
---@param extra? string[] Extra ssh options for this call.
---@return outpost.Result
function M.script(host, script, vars, extra)
    vars = vars or {}
    local lines = {}
    local names = vim.tbl_keys(vars)
    table.sort(names)
    for _, name in ipairs(names) do
        table.insert(lines, ("%s=%s"):format(name, util.shellquote(vars[name])))
    end
    table.insert(lines, script)
    local args = vim.deepcopy(extra or {})
    vim.list_extend(args, { "--", host, "sh -s" }) -- "--": the host is not an option
    return util.system(M.base(args), { stdin = table.concat(lines, "\n") .. "\n" })
end

---Copy files with rsync.
---@param args string[] rsync arguments after the common ones (sources, destination, flags)
---@return outpost.Result
function M.rsync(args)
    local cmd = { "rsync", "-az", "-e", M.rsh() }
    vim.list_extend(cmd, args)
    return util.system(cmd)
end

---@class outpost.Tunnel
---@field host string
---@field sock string Local socket forwarded to the remote Neovim.
---@field ctl string ssh control socket, used to close the tunnel.

---Seconds a tunnel stays up after the last display left its session.
M.grace = 20

-- Runs on the host for as long as the tunnel should live: waits up to a
-- minute for a UI to attach to the session, then until none is attached (or
-- the session is gone), and then a little longer. Whoever started the display
-- checks the tunnel right after the display closes: still up means it was
-- closed on purpose (detach, quit), gone means the connection was lost.
-- No single quotes or backslashes, so any login shell passes it through.
local WATCH = table.concat({
    -- its process id, next to the link: how the session can tell that this
    -- tunnel, and with it the display behind it, is still there
    [[n="$1"; s="$2"; i=0; echo $$ > "$s.watch";]],
    -- 0: a UI is attached, 1: none is, 2: the session does not answer
    [[uis() { c=$("$n" --server "$s" --remote-expr "len(nvim_list_uis())" 2>/dev/null) || return 2; [ "${c:-0}" -gt 0 ]; };]],
    -- "echo": writing fails once the tunnel is closed from the other end, which
    -- ends this watcher; without it, it would run on for as long as some other
    -- display stays attached
    [[while [ "$i" -lt 12 ]; do uis; [ "$?" -ne 1 ] && break; i=$((i + 1)); echo . || exit 0; sleep 5; done;]],
    [[while uis; do echo . || exit 0; sleep 5; done;]],
    [[sleep "${3:-20}"]],
}, " ")

---Forward a local Unix socket to the session on the host (through its link,
---so the watcher and new connections follow the display when it switches). ssh goes to the background
---once the forward is up, and exits by itself when no UI is attached to the
---session any more.
---@param host string
---@param local_sock string
---@param session outpost.Session
---@return outpost.Tunnel? tunnel, string? err
function M.tunnel(host, local_sock, session)
    local bad = M.check_host(host)
    if bad then
        return nil, bad
    end
    local ctl = local_sock .. ".ctl"
    -- the far end: a link that can be pointed at another session, when there is one
    local target = session.link or session.sock
    local watch = ("sh -c %s sh %s %s %d"):format(
        util.shellquote(WATCH),
        util.shellquote(session.nvim),
        util.shellquote(target),
        M.grace
    )
    local cmd = { "ssh" }
    vim.list_extend(cmd, config.options.ssh_options)
    vim.list_extend(cmd, M.keepalive)
    vim.list_extend(cmd, {
        "-o",
        "ExitOnForwardFailure=yes",
        "-o",
        "StreamLocalBindUnlink=yes",
        "-M",
        "-S",
        ctl,
        "-f",
        "-L",
        local_sock .. ":" .. target,
        "--",
        host,
        watch,
    })
    -- No output pipes: the backgrounded ssh would keep them open and the call
    -- would not return until the tunnel closes.
    local res = util.system(cmd, { stdout = false, stderr = false })
    if res.code ~= 0 then
        return nil, ("ssh exited with code %d"):format(res.code)
    end
    return { host = host, sock = local_sock, ctl = ctl }
end

---Add the way back to a tunnel: a socket on the host (`remote_sock`) that
---leads to `local_sock` on this machine, where the helper listens (see
---scripts/agent.lua). Separate from opening the tunnel, so that a host that
---does not allow it only loses pasting and link opening, not the connection.
---@param tunnel outpost.Tunnel
---@param remote_sock string
---@param local_sock string
---@return boolean ok
function M.back(tunnel, remote_sock, local_sock)
    local res = util.system(
        { "ssh", "-S", tunnel.ctl, "-O", "forward", "-R", remote_sock .. ":" .. local_sock, "--", tunnel.host },
        { timeout = 8000 }
    )
    return res.code == 0
end

---Whether a tunnel is still up. A display that closed while its tunnel is
---gone lost its connection; with the tunnel still up it was closed on purpose.
---@param tunnel outpost.Tunnel
---@return boolean
function M.alive(tunnel)
    if not vim.uv.fs_stat(tunnel.ctl) then
        return false
    end
    local res = vim.system({ "ssh", "-S", tunnel.ctl, "-O", "check", tunnel.host }, { text = true }):wait(5000)
    return res.code == 0
end

---Close a tunnel opened with M.tunnel().
---@param tunnel outpost.Tunnel
function M.close(tunnel)
    -- not through util.system: this also runs from exit handlers, outside a coroutine
    vim.system({ "ssh", "-S", tunnel.ctl, "-O", "exit", tunnel.host }, { text = true }):wait(5000)
    os.remove(tunnel.sock)
    os.remove(tunnel.sock .. ".back") -- the helper notices the tunnel is gone and exits
end

---Remove local sockets whose tunnel is gone.
function M.sweep()
    local dir = M.run_dir()
    for name, kind in vim.fs.dir(dir) do
        if kind == "socket" and name:match("%.sock$") and not vim.uv.fs_stat(vim.fs.joinpath(dir, name .. ".ctl")) then
            os.remove(vim.fs.joinpath(dir, name))
            os.remove(vim.fs.joinpath(dir, name .. ".back"))
        end
    end
end

return M
