-- Minimal init for the test suite: this plugin plus mini.test.
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:sub(2))))
vim.opt.rtp:prepend(root)
vim.opt.rtp:prepend(vim.fs.joinpath(root, "deps", "mini.test"))
vim.o.swapfile = false
if vim.env.OUTPOST_COVERAGE then
    _G.OutpostCoverage = dofile(vim.fs.joinpath(root, "tests", "coverage.lua"))
    _G.OutpostCoverage.start()
end
require("mini.test").setup()

---Unload every outpost module, so a test case starts from a clean plugin.
---All modules go together: reloading only some would leave the others holding
---references to stale instances (for example an old config table).
function _G.reset_outpost()
    for name in pairs(package.loaded) do
        if name == "outpost" or name:match("^outpost%.") then
            package.loaded[name] = nil
        end
    end
    vim.g.outpost = nil
end

---Write a minimal 64-bit little-endian ELF file with one program header.
---@param machine integer e_machine (62 = x86_64, 183 = aarch64)
---@param p_type integer program header type (1 = PT_LOAD, 3 = PT_INTERP: dynamic)
---@param path? string where to write it (default: a temporary file)
---@return string path
function _G.fake_elf(machine, p_type, path)
    local function le(n, bytes)
        local out = {}
        for _ = 1, bytes do
            table.insert(out, string.char(n % 256))
            n = math.floor(n / 256)
        end
        return table.concat(out)
    end
    local head = "\127ELF"
        .. "\2\1\1\0"
        .. string.rep("\0", 8) -- ident
        .. le(2, 2)
        .. le(machine, 2)
        .. le(1, 4) -- type, machine, version
        .. le(0, 8)
        .. le(64, 8)
        .. le(0, 8) -- entry, phoff, shoff
        .. le(0, 4)
        .. le(64, 2)
        .. le(56, 2)
        .. le(1, 2) -- flags, ehsize, phentsize, phnum
        .. le(0, 2)
        .. le(0, 2)
        .. le(0, 2)
    local ph = le(p_type, 4) .. string.rep("\0", 52)
    path = path or vim.fn.tempname()
    local f = assert(io.open(path, "wb"))
    f:write(head .. ph)
    f:close()
    return path
end
