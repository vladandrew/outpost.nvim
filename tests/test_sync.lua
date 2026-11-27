---@diagnostic disable: duplicate-set-field, need-check-nil
local eq = MiniTest.expect.equality
local dir

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            dir = vim.fn.tempname()
            vim.fn.mkdir(dir .. "/lua", "p")
            vim.fn.mkdir(dir .. "/.git", "p")
            vim.fn.writefile({ "-- init" }, dir .. "/init.lua")
            vim.fn.writefile({ "return {}" }, dir .. "/lua/x.lua")
            vim.fn.writefile({ "ref" }, dir .. "/.git/HEAD")
            require("outpost.config").setup({ sync = { config_dir = dir, tools = {} } })
        end,
    },
})

T["config_dir resolves symlinks"] = function()
    local link = vim.fn.tempname()
    vim.uv.fs_symlink(dir, link)
    require("outpost.config").setup({ sync = { config_dir = link } })
    eq(require("outpost.sync").config_dir(), vim.uv.fs_realpath(dir))
end

T["stamp is stable, and changes with the config"] = function()
    local sync = require("outpost.sync")
    local a = sync.stamp({})
    eq(sync.stamp({}), a)
    vim.fn.writefile({ "-- init", "-- more" }, dir .. "/init.lua")
    local b = sync.stamp({})
    MiniTest.expect.no_equality(a, b)
    vim.fn.writefile({ "new file" }, dir .. "/lua/y.lua")
    MiniTest.expect.no_equality(sync.stamp({}), b)
end

T["stamp ignores .git and follows the wanted Neovim version"] = function()
    local sync = require("outpost.sync")
    local a = sync.stamp({})
    vim.fn.writefile({ "another ref, longer" }, dir .. "/.git/HEAD")
    eq(sync.stamp({}), a)
    require("outpost.config").setup({ nvim_version = "v0.1.0", sync = { config_dir = dir, tools = {} } })
    MiniTest.expect.no_equality(sync.stamp({}), a)
end

T["tools: only static binaries for the host architecture ship"] = function()
    require("outpost.config").setup({ sync = { config_dir = dir, tools = { "sh", "outpost-no-such-tool" } } })
    local ship, skipped = require("outpost.sync").tools("x86_64")
    for _, tool in ipairs(ship) do
        eq(require("outpost.util").elf_info(tool.path), true)
    end
    eq(vim.tbl_contains(skipped, "outpost-no-such-tool (not installed locally)"), true)
    eq(#ship + #skipped, 2)
end

T["run"] = MiniTest.new_set()

local function probe(extra)
    return vim.tbl_extend(
        "force",
        { home = "/h", os = "Linux", arch = "x86_64", nvim = true, has = { rsync = true } },
        extra or {}
    )
end

T["run"]["does nothing when the host already has this exact setup"] = function()
    local sync = require("outpost.sync")
    local called = false
    require("outpost.ssh").rsync = function()
        called = true
        return { code = 0, stdout = "", stderr = "" }
    end
    local ok, note = sync.run("box", probe({ stamp = sync.stamp({}) }))
    eq({ ok, note, called }, { true, "up to date", false })
end

T["run"]["needs rsync on both sides"] = function()
    local ok, err = require("outpost.sync").run("box", probe({ has = {} }))
    eq({ ok, err }, { false, "rsync is needed on both machines to sync the setup" })
end

T["run"]["reports which step failed"] = function()
    local sync = require("outpost.sync")
    local remote = require("outpost.remote")
    local ssh = require("outpost.ssh")
    remote.prepare = function()
        return false, "mkdir: permission denied"
    end
    eq({ sync.run("box", probe()) }, { false, "mkdir: permission denied" })

    remote.prepare = function()
        return true
    end
    local stamped = false
    remote.write_stamp = function()
        stamped = true
    end
    local fail_at
    local calls = 0
    ssh.rsync = function()
        calls = calls + 1
        if calls == fail_at then
            return { code = 23, stdout = "", stderr = "rsync: write failed\n" }
        end
        return { code = 0, stdout = "", stderr = "" }
    end
    fail_at, calls = 1, 0
    eq({ sync.run("box", probe()) }, { false, "config sync failed: rsync: write failed" })
    fail_at, calls = 2, 0
    eq({ sync.run("box", probe()) }, { false, "runtime sync failed: rsync: write failed" })
    eq(stamped, false) -- a failed sync must not look complete next time

    fail_at, calls = nil, 0
    eq({ sync.run("box", probe()) }, { true, "synced config" })
    eq(stamped, true)
end

T["run"]["sends the config with --delete and --checksum, honouring excludes"] = function()
    require("outpost.config").setup({ sync = { config_dir = dir, tools = {}, exclude = { ".git/", "*.log" } } })
    local sent = {}
    require("outpost.remote").prepare = function()
        return true
    end
    require("outpost.remote").write_stamp = function() end
    require("outpost.ssh").rsync = function(args)
        table.insert(sent, args)
        return { code = 0, stdout = "", stderr = "" }
    end
    require("outpost.sync").run("box", probe())
    eq(sent[1], {
        "--delete",
        "--checksum",
        "--filter=P /spell/",
        "--filter=P /spell/**",
        "--exclude",
        ".git/",
        "--exclude",
        "*.log",
        vim.uv.fs_realpath(dir) .. "/",
        "box:.config/outpost/",
    })
    eq(sent[2][2], "box:.local/share/outpost/host/runtime/outpost.lua")
end

T["tools reached through a symlink keep the name they are called by"] = function()
    local bin = vim.fn.tempname()
    vim.fn.mkdir(bin, "p")
    local machine = vim.uv.os_uname().machine == "x86_64" and 62 or 183
    vim.uv.fs_chmod(fake_elf(machine, 1, bin .. "/realname-1.2"), 493)
    vim.uv.fs_symlink("realname-1.2", bin .. "/mytool")
    local saved = vim.env.PATH
    vim.env.PATH = bin .. ":" .. saved
    require("outpost.config").setup({ sync = { config_dir = dir, tools = { "mytool" } } })

    local sent = {}
    require("outpost.remote").prepare = function()
        return true
    end
    require("outpost.remote").write_stamp = function() end
    require("outpost.ssh").rsync = function(args)
        table.insert(sent, args)
        return { code = 0, stdout = "", stderr = "" }
    end
    require("outpost.sync").run("box", probe({ arch = vim.uv.os_uname().machine }))
    vim.env.PATH = saved

    -- second transfer is the tools: the file is sent under the tool's own name
    local tools = sent[2]
    eq(tools[1], "--copy-links")
    eq(vim.fs.basename(tools[2]), "mytool")
    eq(tools[#tools], "box:.local/share/outpost/host/bin/")
end

T["stamp has a part for the setup and one for outpost's runtime"] = function()
    local sync = require("outpost.sync")
    local a = sync.stamp({})
    eq(a:match("^%x+:%x+$") ~= nil, true)
    vim.fn.writefile({ "changed" }, dir .. "/init.lua")
    local b = sync.stamp({})
    -- your setup changed: the first part; outpost's runtime did not: the second
    eq({ a:match("^(%x+):") ~= b:match("^(%x+):"), a:match(":(%x+)$") == b:match(":(%x+)$") }, { true, true })
end

return T
