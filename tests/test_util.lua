---@diagnostic disable: duplicate-set-field, need-check-nil
local eq = MiniTest.expect.equality
local util ---@type table set per case

local T = MiniTest.new_set({
    hooks = {
        pre_case = function()
            reset_outpost()
            util = require("outpost.util")
        end,
    },
})

T["shellquote"] = function()
    eq(util.shellquote("plain"), "'plain'")
    eq(util.shellquote("it's"), [['it'\''s']])
    eq(util.shellquote("a b; rm -rf $HOME"), "'a b; rm -rf $HOME'")
end

T["parse_kv"] = MiniTest.new_set()

T["parse_kv"]["reads key=value lines and ignores the rest"] = function()
    local kv = util.parse_kv("home=/home/x\nnoise line\narch=x86_64\nempty=\n")
    eq(kv, { home = "/home/x", arch = "x86_64", empty = "" })
end

T["parse_kv"]["collects repeated keys into a list"] = function()
    local kv = util.parse_kv("session=a|/x\nsession=b|/y\nsession=c|/z=1\n")
    eq(kv.session, { "a|/x", "b|/y", "c|/z=1" })
end

T["elf_info"] = MiniTest.new_set()

T["elf_info"]["static x86_64"] = function()
    local static, machine = util.elf_info(fake_elf(62, 1)) -- PT_LOAD only
    eq({ static, machine }, { true, "x86_64" })
end

T["elf_info"]["dynamic aarch64"] = function()
    local static, machine = util.elf_info(fake_elf(183, 3)) -- PT_INTERP
    eq({ static, machine }, { false, "aarch64" })
end

T["elf_info"]["not an ELF file"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({ "#!/bin/sh", "echo hi" }, path)
    local static, machine = util.elf_info(path)
    eq({ static, machine }, { false, nil })
    eq({ util.elf_info(path .. "-missing") }, { false })
end

T["ssh_hosts"] = function()
    local path = vim.fn.tempname()
    vim.fn.writefile({
        "Host alpha beta",
        "  HostName 10.0.0.1",
        "host gamma",
        "Host *.example.com !skip",
        "Host alpha",
        "# Host commented",
    }, path)
    eq(util.ssh_hosts(path), { "alpha", "beta", "gamma" })
    eq(util.ssh_hosts(path .. "-missing"), {})
end

T["system"] = MiniTest.new_set()

T["system"]["blocks outside a coroutine"] = function()
    local res = util.system({ "sh", "-c", "printf out; printf err >&2; exit 3" })
    eq(res, { code = 3, stdout = "out", stderr = "err" })
end

T["system"]["yields inside a coroutine"] = function()
    local got
    util.async(function()
        got = util.system({ "sh", "-c", "cat" }, { stdin = "piped" })
    end)
    eq(got, nil) -- not finished yet: the call yielded
    vim.wait(2000, function()
        return got ~= nil
    end)
    eq(got, { code = 0, stdout = "piped", stderr = "" })
end

T["system"]["a missing program is a result, not an exception"] = function()
    local res = util.system({ "outpost-no-such-program-xyz" })
    eq(res.code, 127)
    eq(res.stdout, "")
    eq(res.stderr ~= "", true)

    local got
    util.async(function()
        got = util.system({ "outpost-no-such-program-xyz" })
    end)
    vim.wait(2000, function()
        return got ~= nil
    end)
    eq(got.code, 127)
end

T["ssh hosts are also read from included files"] = function()
    local d = vim.fn.tempname()
    vim.fn.mkdir(d .. "/config.d", "p")
    vim.fn.writefile({ "Host main", "Include config.d/*", "Include " .. d .. "/absolute" }, d .. "/config")
    vim.fn.writefile({ "Host one two", "Include ../config" }, d .. "/config.d/a") -- a loop, ignored
    vim.fn.writefile({ "  host three" }, d .. "/config.d/b")
    vim.fn.writefile({ "Host four *.wild" }, d .. "/absolute")
    eq(util.ssh_hosts(d .. "/config"), { "main", "one", "two", "three", "four" })
end

return T
