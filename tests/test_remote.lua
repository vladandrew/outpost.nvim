---@diagnostic disable: duplicate-set-field, need-check-nil
local eq = MiniTest.expect.equality

-- Replace util.system so no ssh runs; record what would have been sent.
local calls
local function stub(responses)
    calls = {}
    local util = require("outpost.util")
    util.system = function(cmd, opts)
        table.insert(calls, { cmd = cmd, stdin = opts and opts.stdin })
        return table.remove(responses, 1) or { code = 0, stdout = "", stderr = "" }
    end
end

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            require("outpost.config").setup({
                nvim_version = "v0.12.6",
                ssh_options = { "-o", "BatchMode=yes" },
                ssh_multiplex = false,
            })
        end,
    },
})

T["nvim_url"] = function()
    local remote = require("outpost.remote")
    eq(remote.nvim_url("x86_64"), "https://github.com/neovim/neovim/releases/download/v0.12.6/nvim-linux-x86_64.tar.gz")
    eq(remote.nvim_url("aarch64"), "https://github.com/neovim/neovim/releases/download/v0.12.6/nvim-linux-arm64.tar.gz")
    eq(remote.nvim_url("riscv64"), nil)
end

T["probe parses the host report"] = function()
    stub({
        {
            code = 0,
            stdout = "home=/home/u\nos=Linux\narch=x86_64\nhas_curl=1\nhas_rsync=1\nnvim=1\nstamp=abc\n",
            stderr = "",
        },
    })
    local probe = require("outpost.remote").probe("box")
    eq(probe, {
        home = "/home/u",
        os = "Linux",
        arch = "x86_64",
        nvim = true,
        stamp = "abc",
        has = { curl = true, rsync = true },
    })
end

T["probe reports an unreachable host"] = function()
    stub({ { code = 255, stdout = "", stderr = "ssh: connect to host box port 22: No route to host\n" } })
    local probe, err = require("outpost.remote").probe("box")
    eq(probe, nil)
    eq(err, "cannot reach box: ssh: connect to host box port 22: No route to host")
end

T["scripts go over stdin to `sh -s`, with quoted variables first"] = function()
    stub({
        {
            code = 0,
            stdout = "state=started\nname=proj-1\ndir=/srv/it's\nsock=/x/proj-1.sock\nnvim=/x/nvim\n",
            stderr = "",
        },
    })
    local session = require("outpost.remote").start("box", "/srv/it's")
    eq(session, {
        name = "proj-1",
        dir = "/srv/it's",
        sock = "/x/proj-1.sock",
        nvim = "/x/nvim",
        state = "started",
        stale = false,
        hung = false,
        restored = 0,
        recovered = 0,
    })
    eq(calls[1].cmd, { "ssh", "-o", "BatchMode=yes", "--", "box", "sh -s" })
    local lines = vim.split(calls[1].stdin, "\n")
    eq(
        lines,
        vim.list_extend({
            "APP='outpost'",
            [[DIR='/srv/it'\''s']],
            "LINKID=''",
            "REATTACH='0'",
            "RESTORE='1'",
            "VER='v0.12.6'",
            "WANT=''",
        }, vim.list_slice(lines, 8))
    )
end

T["start can ask for a session by name, and reports a restored layout"] = function()
    stub({
        {
            code = 0,
            stdout = "state=started\nrestored=3\nname=proj-1\ndir=/p\nsock=/x/proj-1.sock\nnvim=/x/nvim\n",
            stderr = "",
        },
    })
    require("outpost.config").setup({ ssh_options = {}, ssh_multiplex = false, restore_layout = false })
    local session = require("outpost.remote").start("box", "/p", { name = "proj-1", link = "abc123", reattach = true })
    eq(session.restored, 3)
    local stdin = calls[1].stdin
    for _, var in ipairs({ "WANT='proj-1'", "LINKID='abc123'", "REATTACH='1'", "RESTORE='0'" }) do
        eq(stdin:find(var, 1, true) ~= nil, true)
    end
end

T["start reports the link, and a session that has ended"] = function()
    local remote = require("outpost.remote")
    stub({
        {
            code = 0,
            stdout = "state=running\nlink=/r/run/link-abc\nname=p-1\ndir=/p\nsock=/r/run/p-1.sock\nnvim=/x/nvim\n",
            stderr = "",
        },
    })
    eq(remote.start("box", "/p", { link = "abc" }).link, "/r/run/link-abc")

    stub({ { code = 6, stdout = "error=ended\n", stderr = "" } })
    local session, err = remote.start("box", "/p", { name = "p-1", reattach = true })
    eq({ session, err }, { nil, remote.ENDED })
end

T["the tunnel ends at the session's link when it has one"] = function()
    stub({ { code = 0, stdout = "", stderr = "" } })
    require("outpost.ssh").tunnel(
        "box",
        "/run/l.sock",
        { name = "p", dir = "/p", sock = "/r/run/p.sock", link = "/r/run/link-abc", nvim = "/r/nvim" }
    )
    local cmd = calls[1].cmd
    eq(vim.tbl_contains(cmd, "/run/l.sock:/r/run/link-abc"), true)
    -- the watcher follows the link too, so it keeps the tunnel up after a switch
    eq(cmd[#cmd]:match("' sh '/r/nvim' '/r/run/link%-abc' 20$") ~= nil, true)
end

T["start reports a session that runs an older setup"] = function()
    stub({
        {
            code = 0,
            stdout = "state=running\nstale=1\nname=p-1\ndir=/p\nsock=/x/p-1.sock\nnvim=/x/nvim\n",
            stderr = "",
        },
    })
    local session = require("outpost.remote").start("box", "/p")
    eq({ session.state, session.stale }, { "running", true })
end

T["a quick list gives up on an unreachable host fast"] = function()
    stub({ { code = 0, stdout = "", stderr = "" } })
    require("outpost.remote").list("box", true)
    eq(calls[1].cmd, { "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "--", "box", "sh -s" })
end

T["start returns the host's error message"] = function()
    stub({ { code = 4, stdout = "error=no such directory: /nope\n", stderr = "" } })
    local session, err = require("outpost.remote").start("box", "/nope")
    eq(session, nil)
    eq(err, "no such directory: /nope")
end

T["list handles zero, one and many sessions"] = function()
    local remote = require("outpost.remote")
    stub({ { code = 0, stdout = "", stderr = "" } })
    eq(remote.list("box"), {})
    stub({ { code = 0, stdout = "session=a-1|/srv/a|0|0|0\n", stderr = "" } })
    eq(remote.list("box"), { { name = "a-1", dir = "/srv/a", sock = "", uis = 0, stale = false, hung = false } })
    stub({ { code = 0, stdout = "session=a-1|/srv/a|1|0|0\nsession=b-2|/srv/we|ird|0|1|0\n", stderr = "" } })
    eq(remote.list("box"), {
        { name = "a-1", dir = "/srv/a", sock = "", uis = 1, stale = false, hung = false },
        { name = "b-2", dir = "/srv/we|ird", sock = "", uis = 0, stale = true, hung = false }, -- a | in the path is fine
    })
end

T["install_nvim refuses unsupported hosts"] = function()
    stub({})
    local remote = require("outpost.remote")
    local ok, err = remote.install_nvim("box", { os = "Darwin", arch = "arm64", home = "/x", nvim = false, has = {} })
    eq({ ok, err }, { false, "unsupported remote system Darwin (only Linux for now)" })
    ok, err = remote.install_nvim("box", { os = "Linux", arch = "riscv64", home = "/x", nvim = false, has = {} })
    eq({ ok, err }, { false, "no Neovim release for architecture riscv64" })
    eq(#calls, 0)
end

T["ssh multiplexing adds a shared control connection"] = function()
    require("outpost.config").setup({ ssh_options = {}, ssh_multiplex = true })
    local cmd = require("outpost.ssh").base({ "box" })
    eq(cmd[1], "ssh")
    eq(vim.tbl_contains(cmd, "ControlMaster=auto"), true)
    eq(cmd[#cmd], "box")
end

T["the tunnel command watches the session and survives any login shell"] = function()
    stub({ { code = 0, stdout = "", stderr = "" } })
    local tunnel = require("outpost.ssh").tunnel(
        "box",
        "/run/l.sock",
        { name = "p", dir = "/p", sock = "/r/p.sock", nvim = "/r/nvim" }
    )
    eq(tunnel, { host = "box", sock = "/run/l.sock", ctl = "/run/l.sock.ctl" })
    local cmd = calls[1].cmd
    eq(vim.tbl_contains(cmd, "/run/l.sock:/r/p.sock"), true)
    -- a silent link must be noticed: keep-alives are on
    eq(vim.tbl_contains(cmd, "ServerAliveInterval=5"), true)
    eq(vim.tbl_contains(cmd, "ServerAliveCountMax=3"), true)
    local watch = cmd[#cmd]
    eq(watch:match("^sh %-c '") ~= nil, true)
    eq(watch:match("' sh '/r/nvim' '/r/p.sock' 20$") ~= nil, true) -- nvim, socket, grace seconds
    -- the script itself must hold no quote or backslash (fish, csh, ...)
    local script = watch:match("^sh %-c '(.*)' sh '/r/nvim'")
    eq(script:find("['\\]"), nil)
    -- each round writes to the tunnel, so the watcher ends when it is closed
    eq(select(2, script:gsub("echo %. || exit 0", "")), 2)
end

T["dirs returns nothing when the host cannot be asked"] = function()
    require("outpost.config").setup({
        ssh_options = { "-o", "BatchMode=yes", "-o", "ConnectTimeout=1" },
        ssh_multiplex = false,
    })
    eq(require("outpost.remote").dirs("outpost-no-such-host.invalid", "~/"), {})
end

T["the socket directory survives the process and belongs to the user"] = function()
    local ssh = require("outpost.ssh")
    local saved = vim.env.XDG_RUNTIME_DIR

    local runtime = vim.fn.tempname()
    vim.fn.mkdir(runtime, "p")
    vim.env.XDG_RUNTIME_DIR = runtime
    eq(ssh.run_dir(), runtime .. "/outpost")

    -- without XDG_RUNTIME_DIR: a fixed per-user directory, not Neovim's own
    -- temporary directory (which is deleted when the process exits)
    vim.env.XDG_RUNTIME_DIR = nil
    local dir = ssh.run_dir()
    eq(dir, vim.uv.os_tmpdir() .. "/outpost-" .. vim.uv.getuid())
    eq(vim.startswith(dir, vim.fs.dirname(vim.fn.tempname())), false)
    local st = vim.uv.fs_stat(dir)
    eq({ st.type, st.uid, st.mode % 512 }, { "directory", vim.uv.getuid(), 448 }) -- 0700

    vim.env.XDG_RUNTIME_DIR = saved
end

T["names that could leave the session directory are refused before any ssh call"] = function()
    local remote = require("outpost.remote")
    stub({})
    for _, bad in ipairs({ "../evil", "a/b", "x y", "" }) do
        local session, err = remote.start("box", "/p", { link = bad ~= "" and bad or nil, name = bad })
        eq(session, nil)
        eq(err:match("^invalid ") ~= nil, true)
        eq(remote.stop("box", bad), false)
    end
    eq(remote.start("box", "/p", { link = "../x" }), nil)
    eq(#calls, 0)
end

T["list marks a session that does not respond"] = function()
    stub({ { code = 0, stdout = "session=a-1|/srv/a|1|0|0\nsession=b-2|/srv/b|0|0|1\n", stderr = "" } })
    local listed = require("outpost.remote").list("box")
    eq({ listed[1].hung, listed[2].hung }, { false, true })
end

T["a host name that ssh would read as an option is refused"] = function()
    local remote = require("outpost.remote")
    stub({})
    for _, bad in ipairs({ "-oProxyCommand=touch /tmp/x", "-v", "", "two words", "new\nline" }) do
        local probe, err = remote.probe(bad)
        eq(probe, nil)
        eq(err:find("invalid host name", 1, true) ~= nil, true)
        eq(remote.list(bad), nil)
        eq(remote.stop(bad, "app-1"), false)
        eq(remote.dirs(bad, "~/"), {})
        eq(
            require("outpost.ssh").tunnel(
                bad,
                "/run/l.sock",
                { name = "p", dir = "/p", sock = "/r/p.sock", nvim = "/r/n" }
            ),
            nil
        )
    end
    eq(#calls, 0) -- ssh was never run
end

T["ssh is told where its options end"] = function()
    stub({ { code = 0, stdout = "", stderr = "" } })
    require("outpost.remote").list("box")
    local cmd = calls[1].cmd
    eq({ cmd[#cmd - 2], cmd[#cmd - 1], cmd[#cmd] }, { "--", "box", "sh -s" })
end

T["stop passes force on and reports what held it back"] = function()
    local remote = require("outpost.remote")
    stub({
        {
            code = 0,
            stdout = "displays=1\nunsaved=a.lua\nunsaved=b c.txt\nbusy=claude\nblocked=1\nstopped=0\n",
            stderr = "",
        },
        { code = 0, stdout = "hung=1\ndisplays=0\nblocked=1\nstopped=0\n", stderr = "" },
        { code = 0, stdout = "stopped=1\n", stderr = "" },
    })
    local stopped, err, block = remote.stop("box", "app-1")
    eq({ stopped, err }, { false, nil })
    eq(block, { displays = 1, unsaved = { "a.lua", "b c.txt" }, busy = { "claude" }, hung = false })
    eq(calls[1].stdin:find("FORCE='0'", 1, true) ~= nil, true)

    _, _, block = remote.stop("box", "app-1")
    eq(block, { displays = 0, unsaved = {}, busy = {}, hung = true })

    eq({ remote.stop("box", "app-1", { force = true }) }, { true })
    eq(calls[3].stdin:find("FORCE='1'", 1, true) ~= nil, true)
end

T["reload reports the sessions that took the runtime and those that did not answer"] = function()
    local remote = require("outpost.remote")
    stub({
        { code = 0, stdout = "reloaded=a-1\nfailed=b-2\nreloaded=c-3\n", stderr = "" },
        { code = 0, stdout = "", stderr = "" },
        { code = 255, stdout = "", stderr = "no route" },
    })
    eq({ remote.reload("box") }, { { "a-1", "c-3" }, { "b-2" } })
    eq(calls[1].stdin:find("NAME=''", 1, true) ~= nil, true)
    eq({ remote.reload("box", "a-1") }, { {}, {} })
    eq(calls[2].stdin:find("NAME='a-1'", 1, true) ~= nil, true)
    eq({ remote.reload("box") }, { nil, "no route" })
    eq({ remote.reload("box", "../x") }, { nil, "invalid session name: ../x" })
end

T["the way back is added to a tunnel through its control socket"] = function()
    stub({ { code = 0, stdout = "", stderr = "" }, { code = 255, stdout = "", stderr = "refused" } })
    local ssh = require("outpost.ssh")
    local tunnel = { host = "box", sock = "/run/l.sock", ctl = "/run/l.sock.ctl" }
    eq(ssh.back(tunnel, "/r/run/link-x.back", "/run/l.sock.back"), true)
    eq(
        calls[1].cmd,
        { "ssh", "-S", "/run/l.sock.ctl", "-O", "forward", "-R", "/r/run/link-x.back:/run/l.sock.back", "--", "box" }
    )
    eq(ssh.back(tunnel, "/r/run/link-x.back", "/run/l.sock.back"), false) -- the host does not allow it
end

return T
