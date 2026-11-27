-- Run the test suite: nvim --headless -u tests/minimal_init.lua -l scripts/test.lua
local reporter = MiniTest.gen_reporter.stdout()

if _G.OutpostCoverage then
    -- mini.test executes the cases after this script returns, so the coverage
    -- report is written from the reporter, once the last case has finished
    local finish = reporter.finish
    reporter.finish = function(...)
        _G.OutpostCoverage.report()
        return finish(...)
    end
end

MiniTest.run({
    collect = {
        find_files = function()
            return vim.fn.globpath("tests", "test_*.lua", true, true)
        end,
    },
    execute = { reporter = reporter },
})
