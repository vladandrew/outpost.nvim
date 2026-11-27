---@diagnostic disable: duplicate-set-field, need-check-nil
-- End to end: the whole connect flow against a stand-in host.
--
-- tests/fake-ssh/ssh replaces ssh: the "host" is this machine with HOME set to
-- a temporary directory. Everything else is real: the remote scripts, rsync,
-- the headless Neovim session and the socket the UI would attach to.

local eq = MiniTest.expect.equality

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
local real_path = vim.env.PATH

local home ---@type string fake remote home
local project ---@type string a project directory on the "host"
local config_dir ---@type string local config that gets shipped
local notes ---@type string[] messages outpost reported

---Ask a running session something through its socket.
---@param sock string
---@param expr string
---@return string
local function ask(sock, expr)
    local res = vim.system({ vim.v.progpath, "--server", sock, "--remote-expr", expr }, { text = true }):wait(10000)
    return vim.trim(res.stdout or "")
end

---The notices a session holds for the display that attaches next.
---@param sock string
---@return string
local function pending(sock)
    return ask(sock, "luaeval('vim.json.encode(OutpostPendingNotices and OutpostPendingNotices.list or {})')")
end

---Build a tarball that looks like a Neovim release but runs this Neovim.
---@param dir string
---@param version string
---@return string url_template for config.nvim_download_url
local function fake_release(dir, version)
    local arch = ({ x86_64 = "x86_64", aarch64 = "arm64", arm64 = "arm64" })[vim.uv.os_uname().machine]
    local tree = vim.fs.joinpath(dir, "nvim-linux-" .. arch)
    vim.fn.mkdir(vim.fs.joinpath(tree, "bin"), "p")
    local wrapper = vim.fs.joinpath(tree, "bin", "nvim")
    vim.fn.writefile({ "#!/bin/sh", ('exec "%s" "$@"'):format(vim.v.progpath) }, wrapper)
    vim.uv.fs_chmod(wrapper, 493) -- 0755
    local tarball = vim.fs.joinpath(dir, ("nvim-%s-%s.tar.gz"):format(version, arch))
    local res = vim.system({ "tar", "-czf", tarball, "-C", dir, "nvim-linux-" .. arch }):wait()
    assert(res.code == 0, "could not build the fake release")
    return "file://" .. vim.fs.joinpath(dir, "nvim-%s-%s.tar.gz")
end

local function setup_outpost(extra)
    local version = require("outpost.config").nvim_version()
    require("outpost").setup(vim.tbl_deep_extend("force", {
        nvim_download_url = fake_release(vim.fn.tempname(), version),
        ssh_options = {},
        ssh_multiplex = false,
        open = "tab",
        sync = { config_dir = config_dir, tools = {} },
    }, extra or {}))
end

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            home = vim.fn.tempname()
            vim.fn.mkdir(home, "p")
            home = assert(vim.uv.fs_realpath(home))
            project = home .. "/proj"
            config_dir = vim.fn.tempname()
            vim.fn.mkdir(project .. "/src", "p")
            vim.fn.mkdir(project .. "/docs", "p")
            vim.fn.mkdir(config_dir .. "/lua", "p")
            vim.fn.writefile({ "vim.g.shipped_config = 'v1'" }, config_dir .. "/init.lua")
            vim.fn.writefile({ "return 1" }, config_dir .. "/lua/mod.lua")
            vim.env.OUTPOST_FAKE_HOME = home
            vim.env.PATH = vim.fs.joinpath(root, "tests", "fake-ssh") .. ":" .. real_path
            notes = {}
            require("outpost.util").notify = function(msg)
                table.insert(notes, msg)
            end
            setup_outpost()
        end,
        post_case = function()
            -- stop whatever sessions the case left running on the "host"
            local remote = require("outpost.remote")
            for _, s in ipairs(remote.list("box") or {}) do
                remote.stop("box", s.name, { force = true })
            end
            vim.env.PATH = real_path
            vim.fn.delete(home, "rf")
        end,
    },
})

T["first connect provisions the host and starts a session"] = function()
    local outpost = require("outpost")
    local conn, err = outpost.prepare("box", project)
    eq(err, nil)
    ---@cast conn outpost.Connection

    -- provisioned: Neovim, config, runtime file and stamp are on the host
    local host_root = home .. "/.local/share/outpost/host"
    local version = require("outpost.config").nvim_version()
    eq(vim.fn.executable(host_root .. "/nvim/" .. version .. "/bin/nvim"), 1)
    eq(vim.fn.readfile(home .. "/.config/outpost/init.lua"), { "vim.g.shipped_config = 'v1'" })
    eq(vim.fn.filereadable(home .. "/.config/outpost/lua/mod.lua"), 1)
    eq(vim.fn.filereadable(host_root .. "/runtime/outpost.lua"), 1)
    eq(vim.fn.readfile(host_root .. "/stamp")[1]:match("^%x+:%x+$") ~= nil, true) -- setup:runtime

    -- the session runs in the project, isolated under its own app name
    eq(conn.session.state, "started")
    eq(conn.session.dir, project)
    eq(conn.session.name:match("^proj%-%d+$") ~= nil, true)
    eq(ask(conn.tunnel.sock, "getcwd()"), project)
    eq(ask(conn.tunnel.sock, "g:shipped_config"), "v1")
    eq(ask(conn.tunnel.sock, "stdpath('config')"), home .. "/.config/outpost")
    eq(ask(conn.tunnel.sock, "g:outpost_session.name"), conn.session.name)
    eq(
        ask(conn.tunnel.sock, "get(get(g:, 'clipboard', {}), 'name', '')"),
        vim.api.nvim_ui_send and "outpost (OSC 52)" or ""
    )

    eq(outpost.recent()[1], { host = "box", dir = project })
    require("outpost.ssh").close(conn.tunnel)
    eq(vim.uv.fs_lstat(conn.tunnel.sock), nil)
end

T["connecting again reattaches and does not sync"] = function()
    local outpost = require("outpost")
    local first = assert(outpost.prepare("box", project))
    vim.system({ vim.v.progpath, "--server", first.tunnel.sock, "--remote-expr", "execute('let g:marker = 42')" })
        :wait(10000)
    local stamp_file = home .. "/.local/share/outpost/host/stamp"
    local stamp_before = vim.uv.fs_stat(stamp_file).mtime

    notes = {}
    local second = assert(outpost.prepare("box", project))
    eq(second.session.state, "running")
    eq(second.session.name, first.session.name)
    eq(ask(second.tunnel.sock, "g:marker"), "42") -- same Neovim, state kept
    eq(vim.uv.fs_stat(stamp_file).mtime, stamp_before)
    eq(second.synced, nil)
    eq(first.tunnel.sock ~= second.tunnel.sock, true)

    require("outpost.ssh").close(first.tunnel)
    require("outpost.ssh").close(second.tunnel)
end

T["a changed config is synced on the next connect"] = function()
    local outpost = require("outpost")
    local first = assert(outpost.prepare("box", project))
    require("outpost.ssh").close(first.tunnel)
    require("outpost.remote").stop("box", first.session.name)

    vim.fn.writefile({ "vim.g.shipped_config = 'v2'" }, config_dir .. "/init.lua")
    vim.fn.writefile({ "return 2" }, config_dir .. "/lua/new.lua")
    vim.fn.delete(config_dir .. "/lua/mod.lua")

    notes = {}
    local second = assert(outpost.prepare("box", project))
    eq(second.synced, "synced config")
    eq(vim.fn.filereadable(home .. "/.config/outpost/lua/new.lua"), 1)
    eq(vim.fn.filereadable(home .. "/.config/outpost/lua/mod.lua"), 0) -- removed files go away too
    eq(ask(second.tunnel.sock, "g:shipped_config"), "v2")
    require("outpost.ssh").close(second.tunnel)
end

T["one session per directory; list and stop"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local a = assert(outpost.prepare("box", project))
    local b = assert(outpost.prepare("box", project .. "/src"))
    eq(a.session.name ~= b.session.name, true)

    local listed = assert(remote.list("box"))
    table.sort(listed, function(x, y)
        return x.dir < y.dir
    end)
    eq(
        vim.tbl_map(function(s)
            return s.dir
        end, listed),
        { project, project .. "/src" }
    )

    eq(remote.stop("box", a.session.name), true)
    eq(remote.stop("box", a.session.name), false) -- already gone
    eq(#remote.list("box"), 1)
    require("outpost.ssh").close(a.tunnel)
    require("outpost.ssh").close(b.tunnel)
end

T["remote directories for completion"] = function()
    assert(require("outpost").prepare("box", project))
    local remote = require("outpost.remote")
    eq(remote.dirs("box", project .. "/"), { project .. "/docs/", project .. "/src/" })
    eq(remote.dirs("box", project .. "/s"), { project .. "/src/" })
    eq(remote.dirs("box", "~/pr"), { project .. "/" })
    eq(remote.dirs("box", project .. "/nothing"), {})
end

T["static tools are shipped and put on the session's PATH"] = function()
    -- a "tool" that qualifies: a static executable for this architecture
    local bin = vim.fn.tempname()
    vim.fn.mkdir(bin, "p")
    local machine = vim.uv.os_uname().machine == "x86_64" and 62 or 183
    vim.uv.fs_chmod(fake_elf(machine, 1, bin .. "/outposttool-1.0"), 493)
    vim.uv.fs_symlink("outposttool-1.0", bin .. "/outposttool") -- called by one name, stored under another
    vim.uv.fs_chmod(fake_elf(machine, 3, bin .. "/outpostdyn"), 493) -- dynamic: must stay behind
    vim.env.PATH = bin .. ":" .. vim.env.PATH
    setup_outpost({ sync = { config_dir = config_dir, tools = { "outposttool", "outpostdyn", "outpost-absent" } } })

    local conn = assert(require("outpost").prepare("box", project))
    local host_bin = home .. "/.local/share/outpost/host/bin"
    eq(vim.fn.executable(host_bin .. "/outposttool"), 1)
    eq(vim.uv.fs_stat(host_bin .. "/outpostdyn"), nil)
    eq(conn.synced, "synced config and 1 tools; 2 left out (see :checkhealth outpost)")
    -- nothing about it reaches the messages while connecting
    eq(#vim.tbl_filter(function(n)
        return n:find("synced", 1, true) ~= nil
    end, notes), 0)
    eq(ask(conn.tunnel.sock, "exepath('outposttool')"), host_bin .. "/outposttool")
    require("outpost.ssh").close(conn.tunnel)
end

T["a forced sync runs even when nothing changed"] = function()
    local outpost = require("outpost")
    local first = assert(outpost.prepare("box", project))
    require("outpost.ssh").close(first.tunnel)
    notes = {}
    local second = assert(outpost.prepare("box", project, { force_sync = true }))
    eq(second.synced, "synced config")
    require("outpost.ssh").close(second.tunnel)
end

T["a host without internet gets Neovim uploaded from here"] = function()
    -- on the host, curl and wget fail; this machine can still fetch the release
    vim.fn.mkdir(home .. "/bin", "p")
    for _, tool in ipairs({ "curl", "wget" }) do
        vim.fn.writefile({ "#!/bin/sh", "exit 7" }, home .. "/bin/" .. tool)
        vim.uv.fs_chmod(home .. "/bin/" .. tool, 493)
    end
    local conn, err = require("outpost").prepare("box", project)
    eq(err, nil)
    ---@cast conn outpost.Connection
    local version = require("outpost.config").nvim_version()
    eq(vim.fn.executable(home .. "/.local/share/outpost/host/nvim/" .. version .. "/bin/nvim"), 1)
    eq(ask(conn.tunnel.sock, "getcwd()"), project)
    require("outpost.ssh").close(conn.tunnel)
end

T["a session keeps its identity after :cd"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local conn = assert(outpost.prepare("box", project))
    vim.system({ vim.v.progpath, "--server", conn.tunnel.sock, "--remote-expr", "execute('cd " .. project .. "/src')" })
        :wait(10000)
    eq(ask(conn.tunnel.sock, "getcwd()"), project .. "/src")

    -- listed under the directory it was started in, with its display count
    local listed = assert(remote.list("box"))
    eq(#listed, 1)
    eq({ listed[1].name, listed[1].dir, listed[1].stale }, { conn.session.name, project, false })

    -- so connecting to that directory finds it again instead of starting another
    local again = assert(outpost.prepare("box", listed[1].dir))
    eq({ again.session.state, again.session.name }, { "running", conn.session.name })
    eq(#remote.list("box"), 1)
    require("outpost.ssh").close(conn.tunnel)
    require("outpost.ssh").close(again.tunnel)
end

T["a running session is flagged after the setup changed, until restarted"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local first = assert(outpost.prepare("box", project))
    eq(first.session.stale, false)
    require("outpost.ssh").close(first.tunnel)

    vim.fn.writefile({ "vim.g.shipped_config = 'v2'" }, config_dir .. "/init.lua")
    notes = {}
    local second = assert(outpost.prepare("box", project))
    eq(second.session.stale, true)
    eq(ask(second.tunnel.sock, "g:shipped_config"), "v1") -- still the old Neovim
    eq(remote.list("box")[1].stale, true)
    -- said in the session, where it is seen: this Neovim may be gone by then
    eq(pending(second.tunnel.sock):find("still runs the setup from before the last sync", 1, true) ~= nil, true)
    require("outpost.ssh").close(second.tunnel)

    -- restarting it (stop, then connect) brings the new setup
    remote.stop("box", second.session.name)
    local third = assert(outpost.prepare("box", project))
    eq({ third.session.state, third.session.stale }, { "started", false })
    eq(ask(third.tunnel.sock, "g:shipped_config"), "v2")
    require("outpost.ssh").close(third.tunnel)
end

T["reattaching only works while the session is running"] = function()
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    local ssh = require("outpost.ssh")
    eq(ssh.alive(conn.tunnel), true)

    -- the connection is lost: the tunnel dies, the session does not
    ssh.close(conn.tunnel)
    eq(ssh.alive(conn.tunnel), false)
    local back = assert(outpost.prepare("box", project, { reattach = conn.session.name }))
    eq({ back.session.state, back.session.name }, { "running", conn.session.name })
    ssh.close(back.tunnel)

    -- the session ended meanwhile: do not start a new one in its place
    require("outpost.remote").stop("box", conn.session.name)
    local none, err = outpost.prepare("box", project, { reattach = conn.session.name })
    eq({ none, err }, { nil, outpost.SESSION_ENDED })
    eq(#require("outpost.remote").list("box"), 0)
end

T["the command line connects, lists, reattaches and stops"] = function()
    local function cli(...)
        local res = vim.system({ vim.v.progpath, "-l", root .. "/scripts/cli.lua", ... }, {
            text = true,
            env = { XDG_CONFIG_HOME = vim.fs.dirname(config_dir), NVIM_APPNAME = vim.fs.basename(config_dir) },
        }):wait(60000)
        return res.code, vim.trim(res.stdout or ""), res.stderr or ""
    end
    -- the cli reads its options from outpost.lua next to the user's init.lua
    vim.fn.writefile({
        "return {",
        ("  nvim_download_url = %q,"):format(require("outpost.config").options.nvim_download_url),
        "  ssh_options = {}, ssh_multiplex = false,",
        ("  sync = { config_dir = %q, tools = {} },"):format(config_dir),
        "}",
    }, config_dir .. "/outpost.lua")

    local code, out = cli("connect", "box", project)
    eq(code, 0)
    local sock, ctl, host, name, dir, link = unpack(vim.split(out, "\t"))
    eq({ host, dir, #link }, { "box", project, 12 })
    eq(ask(sock, "getcwd()"), project)

    code, out = cli("list", "box")
    eq({ code, out }, { 0, name .. "\t" .. project })

    code, out = cli("connect", "--reattach", name, "--link", link, "box", project)
    eq(code, 0)
    eq({ vim.split(out, "\t")[4], vim.split(out, "\t")[6] }, { name, link })

    code, out = cli("attach", "box", name)
    eq({ code, vim.split(out, "\t")[4] }, { 0, name })
    eq((cli("attach", "box", "no-such-session")), 1)

    code, out = cli("restart", "box", name)
    eq({ code, out }, { 0, project }) -- stopped; prints where to connect again
    code = cli("connect", "--reattach", name, "box", project)
    eq(code, 3) -- the wrapper stops reconnecting on this

    eq((cli("stop", "box", "no-such-session")), 1)
    eq((cli("bogus")), 1)
    vim.system({ "ssh", "-S", ctl, "-O", "exit", "box" }):wait(5000)
end

---Run a command in a session and wait for it.
local function tell(sock, command)
    vim.system({ vim.v.progpath, "--server", sock, "--remote-expr", ("execute(%s)"):format(vim.fn.string(command)) })
        :wait(10000)
end

T["a running session is attached to by name even when its directory misleads"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local conn = assert(outpost.prepare("box", project))
    -- a session from before start directories were recorded: it only knows its
    -- current directory, and that has changed
    tell(conn.tunnel.sock, "let g:outpost_session = extend(g:outpost_session, {'dir': ''}) | cd " .. project .. "/src")
    os.remove(home .. "/.local/share/outpost/host/run/" .. conn.session.name .. ".pid")
    local listed = assert(remote.list("box"))
    eq(listed[1].dir, project .. "/src") -- what the picker would show

    -- by directory this would start a second, empty session...
    local by_name = assert(outpost.prepare("box", listed[1].dir, { session = listed[1].name }))
    -- ...by name it finds the real one
    eq({ by_name.session.state, by_name.session.name }, { "running", conn.session.name })
    eq(#remote.list("box"), 1)

    local attach = assert(outpost.prepare("box", nil, { reattach = conn.session.name }))
    eq(attach.session.name, conn.session.name)
    for _, c in ipairs({ conn, by_name, attach }) do
        require("outpost.ssh").close(c.tunnel)
    end
end

T["a killed session comes back with its tabs, files and directory"] = function()
    local outpost = require("outpost")
    vim.fn.writefile({ "alpha" }, project .. "/src/a.txt")
    vim.fn.writefile({ "beta" }, project .. "/docs/b.txt")
    local conn = assert(outpost.prepare("box", project))
    eq(conn.session.restored, 0)
    tell(conn.tunnel.sock, "edit src/a.txt | tabnew docs/b.txt | vsplit src/a.txt | cd docs")
    eq(ask(conn.tunnel.sock, "luaeval('OutpostSaveLayout()')"), "true")
    local pid = assert(tonumber(ask(conn.tunnel.sock, "getpid()")))
    require("outpost.ssh").close(conn.tunnel)

    vim.uv.kill(pid, "sigkill") -- no chance to save anything on the way out
    vim.wait(3000, function()
        return vim.uv.kill(pid, 0) ~= 0
    end, 50)

    notes = {}
    local back = assert(outpost.prepare("box", project))
    eq({ back.session.state, back.session.name }, { "started", conn.session.name })
    eq(back.session.restored, 2)
    eq(pending(back.tunnel.sock):find("restored the layout of its last run (2 files)", 1, true) ~= nil, true)
    eq(vim.tbl_contains(notes, "restored the layout of its last run (2 files)"), false)
    eq(ask(back.tunnel.sock, "tabpagenr('$')"), "2")
    eq(ask(back.tunnel.sock, "tabpagenr()"), "2")
    eq(ask(back.tunnel.sock, "winnr('$')"), "2")
    eq(ask(back.tunnel.sock, "getcwd()"), project .. "/docs")
    local names =
        ask(back.tunnel.sock, [[join(sort(map(getbufinfo({'buflisted': 1}), "fnamemodify(v:val.name, ':t')")), ',')]])
    eq(names, "a.txt,b.txt")
    -- still listed under the directory it was started in
    eq(require("outpost.remote").list("box")[1].dir, project)
    require("outpost.ssh").close(back.tunnel)
end

T["stopping saves the layout, so a restart keeps it; the option turns it off"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    vim.fn.writefile({ "alpha" }, project .. "/src/a.txt")
    local conn = assert(outpost.prepare("box", project))
    tell(conn.tunnel.sock, "edit src/a.txt")
    require("outpost.ssh").close(conn.tunnel)
    remote.stop("box", conn.session.name) -- saved on the way out, without an explicit save

    local again = assert(outpost.prepare("box", project))
    eq(again.session.restored, 1)
    eq(ask(again.tunnel.sock, "fnamemodify(bufname(), ':t')"), "a.txt")
    require("outpost.ssh").close(again.tunnel)
    remote.stop("box", again.session.name)

    setup_outpost({ restore_layout = false })
    local fresh = assert(require("outpost").prepare("box", project))
    eq(fresh.session.restored, 0)
    eq(ask(fresh.tunnel.sock, "bufname()"), "")
    require("outpost.ssh").close(fresh.tunnel)
end

T["a display can be moved to another session on the host"] = function()
    local outpost = require("outpost")
    local ssh = require("outpost.ssh")
    local a = assert(outpost.prepare("box", project))
    local b_first = assert(outpost.prepare("box", project .. "/src"))
    ssh.close(b_first.tunnel) -- B keeps running with no display
    local b_name = b_first.session.name
    local function shown_by(conn)
        return ask(conn.tunnel.sock, "g:outpost_session.name")
    end
    local function retarget(conn, name)
        return ask(conn.tunnel.sock, ("luaeval('OutpostRetarget(_A)', %s)"):format(vim.fn.string(name)))
    end
    eq(shown_by(a), a.session.name)

    -- inside A: the other sessions on this host, and the :Outpost command
    eq(ask(a.tunnel.sock, "luaeval('OutpostSessions()')[0].name"), b_name)
    eq(ask(a.tunnel.sock, "len(luaeval('OutpostSessions()'))"), "1")
    eq(ask(a.tunnel.sock, "exists(':Outpost')"), "2")
    eq(ask(a.tunnel.sock, "getcompletion('Outpost switch ', 'cmdline')[0]"), b_name)

    -- A redirects the display's tunnel to B and answers with the address the
    -- display must connect to again: its own end of the same tunnel
    eq(retarget(a, b_name), a.tunnel.sock)
    eq(shown_by(a), b_name) -- same tunnel, other session
    eq(ssh.alive(a.tunnel), true)

    -- B was told about the display, so it can switch on (here: back to A)
    eq(ask(a.tunnel.sock, "g:outpost_session.client.sock"), a.tunnel.sock)
    -- and, passed on with it, the name the host was connected under
    eq(ask(a.tunnel.sock, "g:outpost_session.host"), "box")
    eq(retarget(a, a.session.name), a.tunnel.sock)
    eq(shown_by(a), a.session.name)

    -- switch to B again, then lose the connection: reconnecting with the same
    -- link returns to B, where the display was, not to A, where it started
    retarget(a, b_name)
    ssh.close(a.tunnel)
    local back = assert(outpost.prepare("box", project, { reattach = a.session.name, link = a.link }))
    eq(back.session.name, b_name)
    eq(shown_by(back), b_name)
    ssh.close(back.tunnel)
end

T["a new session can be opened from inside one"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local a = assert(outpost.prepare("box", project))
    local function started(dir)
        return ask(a.tunnel.sock, ("luaeval('OutpostStart(_A)', %s)"):format(vim.fn.string(dir)))
    end

    -- A starts a session for another directory on its host...
    local name = started(project .. "/docs")
    eq(name:match("^docs%-%d+$") ~= nil, true)
    local listed = {}
    for _, s in ipairs(assert(remote.list("box"))) do
        listed[s.name] = s
    end
    eq({ listed[name].dir, listed[name].stale }, { project .. "/docs", false })

    -- ...which is exactly the session the local side finds for that directory
    local b = assert(outpost.prepare("box", project .. "/docs"))
    eq({ b.session.state, b.session.name }, { "running", name })
    eq(ask(b.tunnel.sock, "getcwd()"), project .. "/docs")
    eq(ask(b.tunnel.sock, "g:shipped_config"), "v1") -- same setup as any session
    eq(ask(b.tunnel.sock, "g:outpost_session.dir"), project .. "/docs")

    -- asking again does not start a second one; a relative-looking path resolves
    eq(started(project .. "/docs/"), name)
    eq(started(project .. "/src/../docs"), name)
    eq(#remote.list("box"), 2)

    -- and the display can move there
    eq(ask(a.tunnel.sock, ("luaeval('OutpostRetarget(_A)', %s)"):format(vim.fn.string(name))), a.tunnel.sock)
    eq(ask(a.tunnel.sock, "g:outpost_session.name"), name)

    eq(
        ask(b.tunnel.sock, ("luaeval('select(2, OutpostStart(_A))', %s)"):format(vim.fn.string(project .. "/nope"))),
        "no such directory: " .. project .. "/nope"
    )
    eq(ask(b.tunnel.sock, "join(getcompletion('Outpost ', 'cmdline'), ',')"), "open,reload,switch")
    require("outpost.ssh").close(a.tunnel)
    require("outpost.ssh").close(b.tunnel)
end

T["switching explains itself when it cannot work"] = function()
    local a = assert(require("outpost").prepare("box", project))
    -- a session that does not answer
    eq(
        ask(a.tunnel.sock, "luaeval('select(2, OutpostRetarget(_A))', 'no-such-session')"),
        "session no-such-session does not answer"
    )
    eq(ask(a.tunnel.sock, "len(luaeval('OutpostSessions()'))"), "0")
    -- a display the session was never told about (attached some other way)
    tell(a.tunnel.sock, "let g:outpost_session = extend(g:outpost_session, {'client': {}, 'clients': []})")
    eq(
        ask(a.tunnel.sock, "luaeval('select(2, OutpostRetarget(_A))', 'x')"),
        "this display cannot switch sessions from here; detach and use :Outpost on your machine"
    )
    require("outpost.ssh").close(a.tunnel)
end

T["links of ended sessions are cleaned up"] = function()
    local outpost = require("outpost")
    local a = assert(outpost.prepare("box", project))
    local run = home .. "/.local/share/outpost/host/run"
    eq(vim.uv.fs_lstat(run .. "/link-" .. a.link).type, "link")
    require("outpost.ssh").close(a.tunnel)
    require("outpost.remote").stop("box", a.session.name)
    local b = assert(outpost.prepare("box", project .. "/src"))
    eq(vim.uv.fs_lstat(run .. "/link-" .. a.link), nil) -- swept on the next connect
    eq(vim.uv.fs_lstat(run .. "/link-" .. b.link).type, "link")
    eq(#require("outpost.remote").list("box"), 1) -- links are not mistaken for sessions
    require("outpost.ssh").close(b.tunnel)
end

T["a session that hangs does not take the others down with it"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local a = assert(outpost.prepare("box", project))
    local b = assert(outpost.prepare("box", project .. "/src"))
    local pid = assert(tonumber(ask(a.tunnel.sock, "getpid()")))
    -- A gets stuck: a plugin spinning for much longer than this test runs
    vim.system({
        vim.v.progpath,
        "--server",
        a.tunnel.sock,
        "--remote-expr",
        "luaeval('(function() local t = vim.uv.hrtime() while vim.uv.hrtime() - t < 120e9 do end end)()')",
    })
    vim.wait(700)

    -- listing still returns, says which one is stuck, and B is unaffected
    local started = vim.uv.hrtime()
    local listed = {}
    for _, s in ipairs(assert(remote.list("box"))) do
        listed[s.name] = s
    end
    eq((vim.uv.hrtime() - started) / 1e9 < 20, true)
    eq({ listed[a.session.name].hung, listed[b.session.name].hung }, { true, false })
    eq(listed[a.session.name].dir, project) -- known without asking the stuck session
    eq(ask(b.tunnel.sock, "g:outpost_session.name"), b.session.name)
    local again = assert(outpost.prepare("box", project .. "/src"))
    eq(again.session.state, "running")

    -- stopping it has to be asked for explicitly: what it holds cannot be
    -- checked, and a session waiting at a prompt looks the same
    local stopped, _, block = remote.stop("box", a.session.name)
    eq({ stopped, block.hung }, { false, true })
    eq(vim.uv.kill(pid, 0), 0)
    -- then it is killed, since it cannot be asked to quit
    eq(remote.stop("box", a.session.name, { force = true }), true)
    eq(vim.uv.kill(pid, 0) ~= 0, true)
    eq(#remote.list("box"), 1)
    for _, c in ipairs({ a, b, again }) do
        require("outpost.ssh").close(c.tunnel)
    end
end

T["stop never kills a process that is not the session"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local a = assert(outpost.prepare("box", project))
    local run = home .. "/.local/share/outpost/host/run"
    -- the session records its process id while it runs
    local pid = assert(tonumber(ask(a.tunnel.sock, "getpid()")))
    eq(tonumber(vim.fn.readfile(run .. "/" .. a.session.name .. ".pid")[1]), pid)
    require("outpost.ssh").close(a.tunnel)
    eq(remote.stop("box", a.session.name), true)
    eq(vim.uv.fs_stat(run .. "/" .. a.session.name .. ".pid"), nil)

    -- a leftover id file whose number now belongs to some other process
    local bystander = vim.system({ "sleep", "30" })
    vim.fn.writefile({ tostring(bystander.pid), project }, run .. "/ghost-1.pid")
    vim.fn.writefile({}, run .. "/ghost-1.sock") -- and a dead socket file
    eq(remote.stop("box", "ghost-1"), false)
    eq(vim.uv.kill(bystander.pid, 0), 0) -- still running
    bystander:kill("sigkill")
end

T["a display does not come back to a session that died"] = function()
    local outpost = require("outpost")
    local a = assert(outpost.prepare("box", project))
    local pid = assert(tonumber(ask(a.tunnel.sock, "getpid()")))
    require("outpost.ssh").close(a.tunnel)
    vim.uv.kill(pid, "sigkill") -- leaves its socket file behind
    vim.wait(3000, function()
        return vim.uv.kill(pid, 0) ~= 0
    end, 50)
    local none, err = outpost.prepare("box", project, { reattach = a.session.name, link = a.link })
    eq({ none, err }, { nil, outpost.SESSION_ENDED })
    eq(#require("outpost.remote").list("box"), 0) -- nothing was started in its place
end

T["after a session quits, its tunnel stays for the grace period, then closes"] = function()
    local ssh = require("outpost.ssh")
    ssh.grace = 3
    local a = assert(require("outpost").prepare("box", project))
    require("outpost.remote").stop("box", a.session.name)
    -- still up right after: whoever watches the display sees "closed on purpose"
    eq(ssh.alive(a.tunnel), true)
    local gone = vim.wait(20000, function()
        return not ssh.alive(a.tunnel)
    end, 250)
    eq(gone, true)
end

T["switching to a session with an older runtime says so"] = function()
    local outpost = require("outpost")
    local a = assert(outpost.prepare("box", project))
    local b = assert(outpost.prepare("box", project .. "/src"))
    tell(b.tunnel.sock, "lua OutpostClient = nil")
    eq(
        ask(a.tunnel.sock, ("luaeval('select(2, OutpostRetarget(_A))', %s)"):format(vim.fn.string(b.session.name))),
        ("session %s runs an older outpost; restart it to switch to it"):format(b.session.name)
    )
    require("outpost.ssh").close(a.tunnel)
    require("outpost.ssh").close(b.tunnel)
end

T["a project in a folder with a very long name still gets a session"] = function()
    local outpost = require("outpost")
    local long = project .. "/" .. ("long-folder-name-"):rep(6) -- about 100 characters
    vim.fn.mkdir(long, "p")
    local conn, err = outpost.prepare("box", long)
    eq(err, nil)
    ---@cast conn outpost.Connection
    eq(ask(conn.tunnel.sock, "getcwd()"), long)
    eq(#conn.session.name <= 40, true) -- shortened, so the socket path stays in bounds
    -- opening the same folder from inside another session finds this one
    local other = assert(outpost.prepare("box", project))
    eq(ask(other.tunnel.sock, ("luaeval('OutpostStart(_A)', %s)"):format(vim.fn.string(long))), conn.session.name)
    eq(#require("outpost.remote").list("box"), 2)
    require("outpost.ssh").close(conn.tunnel)
    require("outpost.ssh").close(other.tunnel)
end

T["folders with spaces or a leading dash work"] = function()
    local outpost = require("outpost")
    local spaced = project .. "/my docs"
    vim.fn.mkdir(spaced, "p")
    vim.fn.mkdir(home .. "/-odd", "p")
    local a = assert(outpost.prepare("box", spaced))
    eq(ask(a.tunnel.sock, "getcwd()"), spaced)
    local b = assert(outpost.prepare("box", "-odd")) -- relative to the home directory
    eq(ask(b.tunnel.sock, "getcwd()"), home .. "/-odd")
    eq(require("outpost.remote").dirs("box", project .. "/my"), { spaced .. "/" })
    -- inside a session, :Outpost open completes such folders in a form it accepts back
    eq(
        ask(a.tunnel.sock, ("getcompletion('Outpost open %s/my', 'cmdline')[0]"):format(project)),
        (spaced:gsub(" ", [[\ ]])) .. "/"
    )
    require("outpost.ssh").close(a.tunnel)
    require("outpost.ssh").close(b.tunnel)
end

T["what outpost keeps on the host is closed to other users"] = function()
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    ask(conn.tunnel.sock, "luaeval('OutpostSaveLayout()')")
    local function mode(path)
        local st = assert(vim.uv.fs_stat(path), path)
        return ("%o"):format(st.mode % 512)
    end
    local data = home .. "/.local/share/outpost"
    eq(mode(data), "700")
    eq(mode(data .. "/host"), "700")
    eq(mode(data .. "/host/run"), "700")
    eq(mode(data .. "/host/sessions"), "700")
    eq(mode(home .. "/.config/outpost"), "700")
    -- the layout file is run by Neovim when the session starts again
    eq(mode(data .. "/host/sessions/" .. conn.session.name .. ".vim"), "600")
    eq(mode(data .. "/host/run/" .. conn.session.name .. ".pid"), "600")
    require("outpost.ssh").close(conn.tunnel)
end

T["a spelling dictionary added to on the host survives the next sync"] = function()
    local outpost = require("outpost")
    local first = assert(outpost.prepare("box", project))
    require("outpost.ssh").close(first.tunnel)
    local remote_config = home .. "/.config/outpost"
    vim.fn.mkdir(remote_config .. "/spell", "p")
    vim.fn.writefile({ "veriguard" }, remote_config .. "/spell/en.utf-8.add")
    vim.fn.writefile({ "stray" }, remote_config .. "/made-on-the-host.lua")

    vim.fn.writefile({ "vim.g.shipped_config = 'v2'" }, config_dir .. "/init.lua")
    local second = assert(outpost.prepare("box", project))
    eq(vim.fn.readfile(remote_config .. "/init.lua"), { "vim.g.shipped_config = 'v2'" }) -- it did sync
    eq(vim.fn.readfile(remote_config .. "/spell/en.utf-8.add"), { "veriguard" })
    eq(vim.fn.filereadable(remote_config .. "/made-on-the-host.lua"), 0) -- anything else still mirrors the laptop
    require("outpost.ssh").close(second.tunnel)
end

T["a session gets the PATH of a login shell, with the shipped tools first"] = function()
    -- ssh runs commands with a bare PATH; what the user's profile adds (cargo,
    -- ~/.local/bin, ...) must be there for language servers and terminals
    vim.fn.writefile(
        { 'PATH="$HOME/my-tools:$PATH"', "export PATH", "echo noise from the profile" },
        home .. "/.profile"
    )
    local saved = vim.env.SHELL
    vim.env.SHELL = "/bin/sh"
    local conn = assert(require("outpost").prepare("box", project))
    vim.env.SHELL = saved
    local path = vim.split(ask(conn.tunnel.sock, "$PATH"), ":")
    eq(vim.tbl_contains(path, home .. "/my-tools"), true)
    eq(path[1], home .. "/.local/share/outpost/host/bin")
    require("outpost.ssh").close(conn.tunnel)
end

T["switching uses a display that is still connected, never one that has left"] = function()
    local outpost = require("outpost")
    local ssh = require("outpost.ssh")
    local first = assert(outpost.prepare("box", project)) -- the display in use
    local second = assert(outpost.prepare("box", project)) -- a later one, registered last
    local other = assert(outpost.prepare("box", project .. "/src"))
    local run = home .. "/.local/share/outpost/host/run/"
    local watch = run .. "link-" .. second.link .. ".watch"
    vim.wait(5000, function()
        return vim.uv.fs_stat(watch) ~= nil and vim.uv.fs_stat(run .. "link-" .. first.link .. ".watch") ~= nil
    end, 50)
    local pid = vim.trim(vim.fn.readfile(watch)[1])

    -- the later display leaves; its registration is still the newest one
    ssh.close(second.tunnel)
    vim.wait(5000, function()
        return vim.uv.fs_stat("/proc/" .. pid) == nil
    end, 50)
    eq(
        ask(first.tunnel.sock, ("luaeval('OutpostRetarget(_A)', %s)"):format(vim.fn.string(other.session.name))),
        first.tunnel.sock
    )

    -- with no display left there is nobody to move: say so, send nobody anywhere
    local first_watch = vim.trim(vim.fn.readfile(run .. "link-" .. first.link .. ".watch")[1])
    local sock = home .. "/.local/share/outpost/host/run/" .. first.session.name .. ".sock"
    ssh.close(first.tunnel)
    vim.wait(5000, function()
        return vim.uv.fs_stat("/proc/" .. first_watch) == nil
    end, 50)
    eq(
        ask(sock, ("luaeval('({ OutpostRetarget(_A) })[2]', %s)"):format(vim.fn.string(other.session.name))),
        "this display cannot switch sessions from here; detach and use :Outpost on your machine"
    )
    ssh.close(other.tunnel)
end

T["the plugin installed on the host leaves switching in place working"] = function()
    -- what a plugin manager does on the host: the plugin is on the runtime path
    vim.fn.writefile({ ("vim.opt.rtp:prepend(%q)"):format(root) }, config_dir .. "/init.lua")
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    eq(ask(conn.tunnel.sock, "exists(':Outpost')"), "2")
    -- the switcher answers (with its error for a session that is not there),
    -- not the plugin's usage message
    local res = vim.system(
        { vim.v.progpath, "--server", conn.tunnel.sock, "--remote-expr", "execute('Outpost switch nope-1')" },
        { text = true }
    ):wait(10000)
    local said = (res.stdout or "") .. (res.stderr or "")
    local expected = vim.fn.exists(":connect") == 2 and "session nope-1 does not answer"
        or "switching sessions needs Neovim 0.12 or newer"
    eq(said:find(expected, 1, true) ~= nil, true)
    require("outpost.ssh").close(conn.tunnel)
end

T["a stuck session does not freeze the others from the inside"] = function()
    local outpost = require("outpost")
    local a = assert(outpost.prepare("box", project))
    local b = assert(outpost.prepare("box", project .. "/src"))
    local busy = vim.system({
        vim.v.progpath,
        "--server",
        b.tunnel.sock,
        "--remote-expr",
        "luaeval('(function() local t = vim.uv.hrtime() while vim.uv.hrtime() - t < 7e9 do end end)()')",
    })
    vim.wait(500)
    local t = vim.uv.hrtime()
    ask(a.tunnel.sock, "luaeval('#OutpostSessions()')")
    eq((vim.uv.hrtime() - t) / 1e9 < 4.5, true)
    busy:wait(15000)
    -- and once it answers again it is listed as before
    eq(ask(a.tunnel.sock, "luaeval('OutpostSessions()[1].name')"), b.session.name)
    require("outpost.ssh").close(a.tunnel)
    require("outpost.ssh").close(b.tunnel)
end

T["the directory prompt opens at once in the home folder, and the home is found even with only hidden folders"] = function()
    local bare = vim.fn.tempname()
    vim.fn.mkdir(bare .. "/.config", "p")
    bare = assert(vim.uv.fs_realpath(bare))
    vim.env.OUTPOST_FAKE_HOME = bare
    local shown
    local real_input = vim.ui.input
    vim.ui.input = function(opts)
        shown = opts.default
    end
    require("outpost").ask_dir("box")
    vim.ui.input = real_input
    vim.env.OUTPOST_FAKE_HOME = home
    eq(shown, "~/")
    vim.env.OUTPOST_FAKE_HOME = bare
    eq(require("outpost.remote").home("box"), bare)
    vim.env.OUTPOST_FAKE_HOME = home
end

T["yanks only go to the terminal when this Neovim can send them there"] = function()
    -- before Neovim 0.12 a headless session can only write them to its own log
    local conn = assert(require("outpost").prepare("box", project))
    eq(ask(conn.tunnel.sock, "exists('g:clipboard')"), vim.api.nvim_ui_send and "1" or "0")
    require("outpost.ssh").close(conn.tunnel)
end

T["stop leaves a session running when it would take work with it"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local conn = assert(outpost.prepare("box", project))
    local name = conn.session.name
    local pid = assert(tonumber(ask(conn.tunnel.sock, "getpid()")))

    -- nothing to lose: stops as before
    local idle = assert(outpost.prepare("box", project .. "/docs"))
    eq({ remote.stop("box", idle.session.name) }, { true })

    -- an unsaved file and a program running in a terminal
    vim.fn.writefile({ "saved" }, project .. "/notes.txt")
    tell(conn.tunnel.sock, "edit notes.txt | call setline(1, 'not saved') | enew | terminal sleep 300")
    vim.wait(500)
    local stopped, err, block = remote.stop("box", name)
    eq({ stopped, err }, { false, nil })
    eq(block.unsaved, { "notes.txt" })
    eq(block.busy, { "sleep" })
    eq({ block.displays, block.hung }, { 0, false })
    eq(vim.uv.kill(pid, 0), 0) -- still running
    eq(ask(conn.tunnel.sock, "getbufline(bufnr('notes.txt'), 1)[0]"), "not saved")

    -- asked for explicitly, it stops
    eq({ remote.stop("box", name, { force = true }) }, { true })
    vim.wait(3000, function()
        return vim.uv.kill(pid, 0) ~= 0
    end, 50)
    eq(vim.uv.kill(pid, 0) ~= 0, true)
    require("outpost.ssh").close(conn.tunnel)
    require("outpost.ssh").close(idle.tunnel)
end

T["reload loads a newer runtime into a running session and keeps what it knows"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local conn = assert(outpost.prepare("box", project))
    tell(conn.tunnel.sock, "edit src/x.txt | call setline(1, 'typed')")
    local runtime = home .. "/.local/share/outpost/host/runtime/outpost.lua"
    local lines = vim.fn.readfile(runtime)
    table.insert(lines, 1, "vim.g.outpost_runtime_marker = 'newer'")
    vim.fn.writefile(lines, runtime)

    eq({ remote.reload("box") }, { { conn.session.name }, {} })
    eq(ask(conn.tunnel.sock, "g:outpost_runtime_marker"), "newer")
    -- the session is the same one: its buffer, its display and its host name
    eq(ask(conn.tunnel.sock, "getline(1)"), "typed")
    eq(ask(conn.tunnel.sock, "g:outpost_session.client.sock"), conn.tunnel.sock)
    eq(ask(conn.tunnel.sock, "g:outpost_session.host"), "box")
    eq(ask(conn.tunnel.sock, "g:outpost_session.dir"), project)
    eq(ask(conn.tunnel.sock, "g:outpost_session.ready"), "1")
    -- from inside, with the command; twice, to show nothing piles up
    tell(conn.tunnel.sock, "Outpost reload")
    tell(conn.tunnel.sock, "Outpost reload")
    eq(ask(conn.tunnel.sock, "exists(':Outpost')"), "2")
    eq(ask(conn.tunnel.sock, "luaeval('OutpostSaveLayout()')"), "true")
    eq({ remote.reload("box", "nobody-1") }, { {}, {} })
    remote.stop("box", conn.session.name, { force = true })
    require("outpost.ssh").close(conn.tunnel)
end

T["unsaved changes come back after a session is killed"] = function()
    local outpost = require("outpost")
    vim.fn.writefile({ "first on disk" }, project .. "/one.txt")
    vim.fn.writefile({ "second on disk" }, project .. "/two.txt")
    vim.fn.writefile({ "untouched" }, project .. "/three.txt")
    local conn = assert(outpost.prepare("box", project))
    -- two.txt ends up in a hidden buffer, one.txt in the window
    tell(
        conn.tunnel.sock,
        "set hidden | edit two.txt | call setline(1, 'second, unsaved') | preserve"
            .. " | edit three.txt | edit one.txt | call setline(1, 'first, unsaved') | preserve"
    )
    eq(ask(conn.tunnel.sock, "luaeval('OutpostSaveLayout()')"), "true")
    local pid = assert(tonumber(ask(conn.tunnel.sock, "getpid()")))
    vim.uv.kill(pid, "sigkill")
    vim.wait(3000, function()
        return vim.uv.kill(pid, 0) ~= 0
    end, 50)
    require("outpost.ssh").close(conn.tunnel)

    local again = assert(outpost.prepare("box", project))
    eq(again.session.state, "started")
    eq(again.session.recovered, 2)
    eq(ask(again.tunnel.sock, "getbufline(bufnr('one.txt'), 1)[0]"), "first, unsaved")
    eq(ask(again.tunnel.sock, "getbufline(bufnr('two.txt'), 1)[0]"), "second, unsaved")
    eq(ask(again.tunnel.sock, "getbufvar(bufnr('one.txt'), '&modified')"), "1")
    eq(ask(again.tunnel.sock, "getbufvar(bufnr('two.txt'), '&modified')"), "1")
    eq(ask(again.tunnel.sock, "getbufvar(bufnr('three.txt'), '&modified')"), "0")
    -- nothing was written for the user: the files are as they were
    eq(vim.fn.readfile(project .. "/one.txt"), { "first on disk" })
    eq(vim.fn.readfile(project .. "/two.txt"), { "second on disk" })
    eq(pending(again.tunnel.sock):find("recovered unsaved changes in 2 files", 1, true) ~= nil, true)

    -- the old swap files are used up: a later start does not recover again
    tell(again.tunnel.sock, "silent! wall")
    require("outpost.remote").stop("box", again.session.name, { force = true })
    require("outpost.ssh").close(again.tunnel)
    local third = assert(outpost.prepare("box", project))
    eq(third.session.recovered, 0)
    eq(vim.fn.readfile(project .. "/one.txt"), { "first, unsaved" }) -- it was saved
    require("outpost.ssh").close(third.tunnel)
end

T["a session can paste from the display's machine and open web links there"] = function()
    local clip, opened = vim.fn.tempname(), vim.fn.tempname()
    vim.fn.writefile({ "from the laptop", "second line" }, clip)
    vim.env.OUTPOST_TEST_CLIPBOARD, vim.env.OUTPOST_TEST_OPENED = clip, opened
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    vim.env.OUTPOST_TEST_CLIPBOARD, vim.env.OUTPOST_TEST_OPENED = nil, nil
    local sock = conn.tunnel.sock

    eq(ask(sock, "luaeval('OutpostClipboardRead()')"), "from the laptop\nsecond line")
    if vim.api.nvim_ui_send then
        eq(ask(sock, "join(getreg('+', 1, 1), '|') . ' ' . getregtype('+')"), "from the laptop|second line V")
    end

    -- web links go to the display's machine: directly, through vim.ui.open,
    -- and from programs in the session through xdg-open
    eq(ask(sock, "luaeval('OutpostOpenLocal(_A)', 'https://example.com/a?b=1')"), "true")
    eq(ask(sock, "luaeval('vim.ui.open(_A):wait().code', 'http://example.com/gx')"), "0")
    local shim = home .. "/.local/share/outpost/host/bin/xdg-open"
    tell(sock, ("call jobstart([%s, %s])"):format(vim.fn.string(shim), vim.fn.string("https://example.com/it's")))
    vim.wait(5000, function()
        return #vim.fn.readfile(opened) == 3
    end, 50)
    eq(vim.fn.readfile(opened), { "https://example.com/a?b=1", "http://example.com/gx", "https://example.com/it's" })
    eq(ask(sock, "$BROWSER"), shim)

    -- only web links: nothing else is passed on, whatever asks
    for _, bad in ipairs({ "file:///etc/passwd", "javascript:alert(1)", "https://x.test/a b", "/etc/passwd" }) do
        eq(ask(sock, ("luaeval('OutpostOpenLocal(_A)', %s)"):format(vim.fn.string(bad))), "false")
    end
    eq(#vim.fn.readfile(opened), 3)

    -- the helper goes away with the tunnel
    local back = sock .. ".back"
    eq(vim.uv.fs_stat(back) ~= nil, true)
    require("outpost.ssh").close(conn.tunnel)
    local function helpers()
        return vim.trim(vim.system({ "pgrep", "-f", "agent.lua " .. back }, { text = true }):wait().stdout or "")
    end
    vim.wait(8000, function()
        return helpers() == ""
    end, 200)
    eq(helpers(), "")
end

T["pasting and link opening can be turned off, and the helper answers nothing else"] = function()
    local clip, opened = vim.fn.tempname(), vim.fn.tempname()
    vim.fn.writefile({ "secret" }, clip)
    vim.env.OUTPOST_TEST_CLIPBOARD, vim.env.OUTPOST_TEST_OPENED = clip, opened
    setup_outpost({ local_clipboard = false })
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    eq(ask(conn.tunnel.sock, "luaeval('OutpostClipboardRead() == nil')"), "true")
    eq(ask(conn.tunnel.sock, "luaeval('OutpostOpenLocal(_A)', 'https://example.com/ok')"), "true")

    -- straight to the helper's socket: no other request is understood
    local function request(line)
        local res = vim.system({ vim.v.progpath, "-l", "-" }, {
            text = true,
            stdin = ([[
                local pipe, done, out = vim.uv.new_pipe(false), false, ""
                pipe:connect(%q, function()
                    pipe:write(%q)
                    pipe:read_start(function(_, data)
                        if data then out = out .. data else done = true end
                    end)
                end)
                vim.wait(3000, function() return done end, 10)
                io.stdout:write(out)
            ]]):format(conn.tunnel.sock .. ".back", line .. "\n"),
        }):wait(8000)
        return vim.trim(res.stdout or "")
    end
    eq(request("paste"), "err clipboard access is turned off")
    eq(request("open file:///etc/passwd"), "err not a web link")
    eq(request("lua os.execute('id')"), "err unknown request")
    eq(request("open https://example.com/direct"), "ok")
    require("outpost.ssh").close(conn.tunnel)

    -- both off: no helper at all
    setup_outpost({ local_clipboard = false, local_open = false })
    local quiet = assert(outpost.prepare("box", project))
    eq(vim.uv.fs_stat(quiet.tunnel.sock .. ".back"), nil)
    eq(ask(quiet.tunnel.sock, "luaeval('OutpostOpenLocal(_A)', 'https://example.com/no')"), "false")
    require("outpost.ssh").close(quiet.tunnel)
    vim.env.OUTPOST_TEST_CLIPBOARD, vim.env.OUTPOST_TEST_OPENED = nil, nil
end

T["outpost-nvim reconnects a handed-over window after the connection was lost"] = function()
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    local log = tmp .. "/log"
    -- stands in for nvim: as the editor it hands its window over the way
    -- outpost does (record written, then exits); as a display it notes what
    -- it was shown and closes; `-l` runs the real one (outpost's command line)
    local fake = tmp .. "/nvim"
    vim.fn.writefile({
        "#!/bin/sh",
        'if [ "$1" = "-l" ]; then exec ' .. vim.fn.shellescape(vim.v.progpath) .. ' "$@"; fi',
        'if [ "$1" = "--remote-ui" ]; then echo "display $3" >>' .. vim.fn.shellescape(log) .. "; exit 0; fi",
        'printf \'%s\\t%s\\t%s\\t%s\\t%s\\n\' box "$HAND_NAME" "$HAND_DIR" "$HAND_LINK" "$HAND_CTL" >"$OUTPOST_HANDOVER"',
        "exit 0",
    }, fake)
    vim.uv.fs_chmod(fake, 493)
    local run = vim.fn.tempname()
    vim.fn.mkdir(run, "p")
    local function launch(ctl)
        local env = {
            OUTPOST_NVIM = fake,
            HAND_NAME = conn.session.name,
            HAND_DIR = conn.session.dir,
            HAND_LINK = conn.link,
            HAND_CTL = ctl,
            XDG_RUNTIME_DIR = run,
        }
        return vim.system({ root .. "/bin/outpost-nvim", "somefile.txt" }, { text = true, env = env }):wait(60000)
    end

    -- closed on purpose: the tunnel is still up, nothing else happens
    local res = launch(conn.tunnel.ctl)
    eq(res.code, 0)
    eq(vim.fn.filereadable(log), 0)

    -- the connection was lost: the same session comes back in this terminal
    require("outpost.ssh").close(conn.tunnel)
    res = launch(conn.tunnel.ctl)
    eq(res.code, 0)
    eq(res.stderr:find("connection to box lost; the session keeps running", 1, true) ~= nil, true)
    eq(res.stderr:find("reconnected to box", 1, true) ~= nil, true)
    local shown = vim.fn.readfile(log)
    eq(#shown, 1)
    eq(shown[1]:match("^display /.+%.sock$") ~= nil, true)
    local sessions = require("outpost.remote").list("box")
    eq(#sessions, 1) -- reattached, not started anew
    eq(sessions[1].name, conn.session.name)
    eq(vim.fn.glob(run .. "/outpost/handover-*", false, true), {})
end

T["outpost-nvim is plain nvim when no window was handed over"] = function()
    local tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    local fake = tmp .. "/nvim"
    vim.fn.writefile({ "#!/bin/sh", 'echo "args: $*"', "exit 7" }, fake)
    vim.uv.fs_chmod(fake, 493)
    local res = vim.system(
        { root .. "/bin/outpost-nvim", "a b.txt", "-c", "q" },
        { text = true, env = { OUTPOST_NVIM = fake, XDG_RUNTIME_DIR = tmp } }
    ):wait(10000)
    eq({ res.code, vim.trim(res.stdout) }, { 7, "args: a b.txt -c q" })
end

---A display in the current window (a terminal running `nvim --remote-ui`).
---@return integer job
local function show(sock)
    local cmd = { vim.v.progpath, "--remote-ui", "--server", sock }
    if vim.fn.has("nvim-0.11") == 1 then
        return vim.fn.jobstart(cmd, { term = true })
    end
    return vim.fn.termopen(cmd) ---@diagnostic disable-line: deprecated
end

T["a display that comes back replaces the one it left behind"] = function()
    -- after a suspend the host may still think the old display is attached;
    -- left there, it would keep the session at that display's size
    local outpost = require("outpost")
    local a = assert(outpost.prepare("box", project))
    vim.cmd("vsplit | vertical resize 30 | resize 8")
    local old = show(a.tunnel.sock)
    vim.wait(5000, function()
        return ask(a.tunnel.sock, "len(nvim_list_uis())") == "1"
    end, 50)
    eq(ask(a.tunnel.sock, "&columns"), "30")

    -- the same display reconnecting: same link, larger window
    local b = assert(outpost.prepare("box", project, { reattach = a.session.name, link = a.link }))
    vim.cmd("tabnew")
    show(b.tunnel.sock)
    vim.wait(5000, function()
        return ask(b.tunnel.sock, "len(nvim_list_uis())") == "1" and ask(b.tunnel.sock, "&columns") ~= "30"
    end, 50)
    eq(ask(b.tunnel.sock, "len(nvim_list_uis())"), "1")
    eq(tonumber(ask(b.tunnel.sock, "&columns")) > 30, true)
    eq(vim.fn.jobwait({ old }, 3000)[1] ~= -1, true) -- the old display was let go
    vim.cmd("silent! tabonly! | silent! only!")
    require("outpost.ssh").close(a.tunnel)
    require("outpost.ssh").close(b.tunnel)
end

T["stop still sees unsaved changes in a session from an older outpost"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local conn = assert(outpost.prepare("box", project))
    vim.fn.writefile({ "saved" }, project .. "/notes.txt")
    tell(conn.tunnel.sock, "edit notes.txt | call setline(1, 'not saved') | enew | terminal sleep 300")
    -- what a session started before this outpost has: none of the newer calls
    tell(conn.tunnel.sock, "lua OutpostUnsaved, OutpostBusy = nil, nil")
    vim.wait(500)
    local stopped, _, block = remote.stop("box", conn.session.name)
    eq(stopped, false)
    eq(block.unsaved, { "notes.txt" })
    eq(#block.busy, 1) -- a running terminal, even if it cannot tell what runs there
    remote.stop("box", conn.session.name, { force = true })
    require("outpost.ssh").close(conn.tunnel)
end

T["the link opener hands other things on without calling itself"] = function()
    local conn = assert(require("outpost").prepare("box", project))
    local bin = home .. "/.local/share/outpost/host/bin"
    -- the same folder twice, spelled differently: it must not mistake itself
    -- for the host's own xdg-open
    local res = vim.system({ "/bin/sh", "-c", "xdg-open notes.txt" }, {
        text = true,
        env = { PATH = bin .. "/:" .. bin .. ":/nonexistent", NVIM = "" },
        timeout = 5000,
    }):wait()
    eq(res.code, 3) -- nobody to hand it to, said so at once
    require("outpost.ssh").close(conn.tunnel)
end

T["notices about a session are shown in it once a display attaches"] = function()
    local outpost = require("outpost")
    local conn = assert(outpost.prepare("box", project))
    eq(pending(conn.tunnel.sock):find("started session " .. conn.session.name, 1, true) ~= nil, true)
    vim.cmd("tabnew")
    local job
    if vim.fn.has("nvim-0.11") == 1 then
        job = vim.fn.jobstart({ vim.v.progpath, "--remote-ui", "--server", conn.tunnel.sock }, { term = true })
    else
        job = vim.fn.termopen({ vim.v.progpath, "--remote-ui", "--server", conn.tunnel.sock }) ---@diagnostic disable-line: deprecated
    end
    -- in a corner window, not as a message: a message too wide for the
    -- screen would stop the session at a "Press ENTER" prompt
    local shown = "luaeval('(function() for _, w in ipairs(vim.api.nvim_list_wins()) do"
        .. ' if vim.api.nvim_win_get_config(w).relative ~= "" then'
        .. ' return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false), " ") end end'
        .. ' return "" end)()\')'
    vim.wait(5000, function()
        return ask(conn.tunnel.sock, shown):find("started session", 1, true) ~= nil
    end, 50)
    eq(ask(conn.tunnel.sock, shown):find("outpost: started session " .. conn.session.name, 1, true) ~= nil, true)
    eq(ask(conn.tunnel.sock, "mode()"), "n") -- not waiting for a key
    eq(pending(conn.tunnel.sock), "[]") -- shown once, not again for the next display
    vim.fn.jobstop(job)
    vim.cmd("silent! tabclose!")
    require("outpost.ssh").close(conn.tunnel)
end

T["after a reload a session counts as up to date, unless the setup itself changed"] = function()
    local outpost = require("outpost")
    local remote = require("outpost.remote")
    local conn = assert(outpost.prepare("box", project))
    local stamp_file = home .. "/.local/share/outpost/host/stamp"
    local stamp = vim.fn.readfile(stamp_file)[1]
    local setup, runtime = stamp:match("^(%x+):(%x+)$")
    eq(setup ~= nil, true)

    -- a newer outpost was synced: only the runtime part of the stamp moves
    vim.fn.writefile({ setup .. ":" .. ("0"):rep(#runtime) }, stamp_file, "b")
    eq(remote.list("box")[1].stale, true)
    remote.reload("box")
    eq(remote.list("box")[1].stale, false) -- it runs that runtime now

    -- your setup changed: a reload does not load it, so it stays flagged
    vim.fn.writefile({ ("1"):rep(#setup) .. ":" .. ("0"):rep(#runtime) }, stamp_file, "b")
    remote.reload("box")
    eq(remote.list("box")[1].stale, true)
    require("outpost.ssh").close(conn.tunnel)
end

T["errors are reported, not raised"] = function()
    local outpost = require("outpost")
    local conn, err = outpost.prepare("unreachable", "~")
    eq(conn, nil)
    eq(err, "cannot reach unreachable: ssh: connect to host unreachable port 22: No route to host")

    conn, err = outpost.prepare("box", home .. "/no/such/dir")
    eq(conn, nil)
    eq(err, "no such directory: " .. home .. "/no/such/dir")
end

T["a host that cannot run the release is reported"] = function()
    setup_outpost({ nvim_download_url = "file:///nonexistent/nvim-%s-%s.tar.gz" })
    -- the host cannot download, and the local fallback cannot either
    local conn, err = require("outpost").prepare("box", project)
    eq(conn, nil)
    eq(err:match("^could not download Neovim on either side") ~= nil, true)
end

return T
