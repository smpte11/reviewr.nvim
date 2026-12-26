-- reviewr.vcs: VCS backend selection
local Git = require("reviewr.git")

local M = {}

function M.backend(repo)
  return Git.new(repo)
end

function M.root(cwd)
  return Git.root(cwd or vim.fn.getcwd())
end

M.lines = Git.lines

return M
