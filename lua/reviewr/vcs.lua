-- reviewr.vcs: VCS backend selection
local config = require("reviewr.config")

local M = {}

local function mode()
  return config.get().vcs or "auto"
end

local function module_for(m)
  if m == "jj" then return require("reviewr.jj") end
  return require("reviewr.git")
end

function M.backend(repo)
  local m = mode()
  if m == "auto" then
    m = (repo and vim.uv.fs_stat(repo .. "/.jj")) and "jj" or "git"
  end
  return module_for(m).new(repo)
end

function M.root(cwd)
  cwd = cwd or vim.fn.getcwd()
  local m = mode()
  if m ~= "git" and vim.fn.executable("jj") == 1 then
    local root = require("reviewr.jj").root(cwd)
    if root then return root end
  end
  if m == "jj" then return nil end
  return require("reviewr.git").root(cwd)
end

M.lines = require("reviewr.git").lines

return M
