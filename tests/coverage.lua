-- Line coverage for the test suite, without external tools.
-- Enabled by `make coverage` (OUTPOST_COVERAGE=1): a line hook records every
-- executed line of the plugin's Lua files, and when the run finishes the
-- result is compared with the lines that hold code (from LuaJIT's bytecode).

local M = {}

local root = assert(vim.uv.fs_realpath(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)))))
local hits = {} ---@type table<string, table<integer, true>>

---Lines of a file that hold executable code, including nested functions.
---@param path string
---@return table<integer, true>?
local function code_lines(path)
    local chunk = loadfile(path)
    local ok, jutil = pcall(require, "jit.util")
    if not chunk or not ok then
        return nil
    end
    local lines = {}
    local function walk(fn)
        local info = jutil.funcinfo(fn)
        for pc = 1, info.bytecodes - 1 do
            local line = jutil.funcinfo(fn, pc).currentline
            if line and line > 0 then
                lines[line] = true
            end
        end
        for n = -1, -(info.gcconsts or 0), -1 do
            local k = jutil.funck(fn, n)
            if type(k) == "proto" then
                walk(k)
            end
        end
    end
    walk(chunk)
    return lines
end

-- Chunk names vary (relative, absolute, through symlinks): resolve each one
-- once and remember which plugin file it is, if any.
local known = {} ---@type table<string, string|false>
local function plugin_file(src)
    local rel = known[src]
    if rel == nil then
        rel = false
        if src:sub(1, 1) == "@" then
            local real = vim.uv.fs_realpath(src:sub(2)) --[[@as string?]]
            if real and real:sub(1, #root + 1) == root .. "/" then
                local r = real:sub(#root + 2)
                if r:match("^lua/") or r:match("^plugin/") then
                    rel = r
                end
            end
        end
        known[src] = rel
    end
    return rel
end

local function hook(_, line)
    local rel = plugin_file(debug.getinfo(2, "S").source)
    if rel then
        local t = hits[rel]
        if not t then
            t = {}
            hits[rel] = t
        end
        t[line] = true
    end
end

---Start recording executed lines. Call M.report() when the tests are done:
---mini.test runs its cases after the test script returns, so the report has
---to be triggered by its reporter, not at script end or on exit.
function M.start()
    if jit then
        jit.off() -- compiled traces do not call line hooks
    end
    debug.sethook(hook, "l")
end

function M.report()
    debug.sethook()
    local files = vim.fn.globpath(root, "lua/outpost/*.lua", true, true)
    vim.list_extend(files, vim.fn.globpath(root, "plugin/*.lua", true, true))
    table.sort(files)
    local out = { "", ("%-28s %7s %7s %7s"):format("file", "lines", "hit", "cover") }
    local total, total_hit = 0, 0
    local missed = {}
    for _, path in ipairs(files) do
        local rel = path:sub(#root + 2)
        local code = code_lines(path)
        if code then
            local n, h, miss = 0, 0, {}
            for line in pairs(code) do
                n = n + 1
                if hits[rel] and hits[rel][line] then
                    h = h + 1
                else
                    table.insert(miss, line)
                end
            end
            table.sort(miss)
            total, total_hit = total + n, total_hit + h
            table.insert(out, ("%-28s %7d %7d %6.1f%%"):format(rel, n, h, n > 0 and 100 * h / n or 100))
            if #miss > 0 then
                missed[rel] = miss
            end
        end
    end
    table.insert(
        out,
        ("%-28s %7d %7d %6.1f%%"):format("TOTAL", total, total_hit, total > 0 and 100 * total_hit / total or 0)
    )
    io.stdout:write(table.concat(out, "\n") .. "\n")
    local detail = { "Lines not executed by the test suite:" }
    local names = vim.tbl_keys(missed)
    table.sort(names)
    for _, rel in ipairs(names) do
        table.insert(detail, ("%s: %s"):format(rel, table.concat(missed[rel], " ")))
    end
    local file = vim.env.OUTPOST_COVERAGE_FILE or vim.fs.joinpath(root, "coverage.txt")
    vim.fn.writefile(vim.list_extend(vim.list_slice(out, 2), vim.list_extend({ "" }, detail)), file)
    io.stdout:write(("details: %s\n"):format(file))
end

return M
