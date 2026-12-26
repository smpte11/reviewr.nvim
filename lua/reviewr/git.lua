-- reviewr.git: git backend, over a worktree or a git directory
local config = require("reviewr.config")

local M = {}

M.EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
M.__index = M

local function lines(raw)
  if not raw or raw == "" then return {} end
  local out = vim.split(raw, "\n", { plain = true })
  if out[#out] == "" then out[#out] = nil end
  return out
end

M.lines = lines

local function new(attrs)
  return setmetatable(attrs, M)
end

function M.new(cwd)
  return new({ cwd = cwd })
end

function M.for_store(git_dir)
  return new({ git_dir = git_dir })
end

local function timeout()
  return (config.get().git and config.get().git.timeout_ms) or 20000
end

function M:run(args, opts)
  opts = opts or {}
  local cmd = { "git" }
  if self.git_dir then
    vim.list_extend(cmd, { "--git-dir", self.git_dir })
  else
    vim.list_extend(cmd, { "-C", self.cwd })
  end
  vim.list_extend(cmd, args or {})
  local sys_opts
  if opts.env then sys_opts = { env = opts.env } end
  local ok, res = pcall(function() return vim.system(cmd, sys_opts):wait(opts.timeout or timeout()) end)
  if not ok then res = { code = -1, stdout = "", stderr = tostring(res) } end
  local code = res.code or -1
  return { ok = code == 0, code = code, stdout = lines(res.stdout), stderr = lines(res.stderr),
    raw_stdout = res.stdout or "", cwd = self.cwd or self.git_dir }
end

function M.root(cwd)
  local r = M.new(cwd):run({ "rev-parse", "--show-toplevel" })
  if not r.ok or not r.stdout[1] then return nil end
  return r.stdout[1]
end

function M:rev_parse(rev)
  local r = self:run({ "rev-parse", rev })
  if not r.ok then return nil end
  return r.stdout[1]
end

function M:resolve_commit(rev)
  return self:rev_parse(rev .. "^{commit}")
end

function M:read_file(ref, path)
  local ref_path = (ref == ":" and ":" or (ref .. ":")) .. path
  local r = self:run({ "show", ref_path })
  if not r.ok then return {} end
  return r.stdout
end

-- A tree of the tracked files as they are in the working tree: committed and
-- staged paths with their current contents, untracked files left out. Built
-- in a copy of the index, so the real index, worktree and refs are untouched.
function M:snapshot()
  local index = self:run({ "rev-parse", "--git-path", "index" }).stdout[1]
  if not index then return nil end
  if not index:match("^/") then index = self.cwd .. "/" .. index end
  local tmp = vim.fn.tempname()
  if vim.fn.filereadable(index) == 1 then
    vim.uv.fs_copyfile(index, tmp)
    -- git trusts an entry's timestamps only if the index is newer than the
    -- file; the copy keeps the index's own times, so a file edited in the
    -- same second as the last commit, at the same size, is still read
    local st = vim.uv.fs_stat(index)
    vim.uv.fs_utime(tmp, st.atime.sec + st.atime.nsec / 1e9, st.mtime.sec + st.mtime.nsec / 1e9)
  end
  local env = { GIT_INDEX_FILE = tmp }
  local add = self:run({ "add", "-u" }, { env = env })
  local tree = add.ok and self:run({ "write-tree" }, { env = env })
  os.remove(tmp)
  if not tree or tree.code ~= 0 then return nil end
  return vim.trim(tree.raw_stdout)
end

function M:diff_files(from, to)
  local range
  if to == ":" then
    range = { "--cached", from }
  elseif to then
    range = { from, to }
  else
    local snap = self:snapshot()
    if not snap then return {} end
    range = { from, snap }
  end
  local function diff(format)
    local args = { "diff", format, "-z" }
    vim.list_extend(args, range)
    return vim.split(self:run(args).raw_stdout, "\0", { plain = true })
  end
  local counts, n = {}, 1
  local stats = diff("--numstat")
  while stats[n] and stats[n] ~= "" do
    local added, deleted, path = stats[n]:match("^(%S+)\t(%S+)\t(.*)$")
    if not added then break end
    if path == "" then
      path, n = stats[n + 2], n + 3
    else
      n = n + 1
    end
    if path then counts[path] = { tonumber(added), tonumber(deleted) } end
  end
  local fields = diff("--name-status")
  local files, i = {}, 1
  while fields[i] and fields[i] ~= "" and fields[i + 1] do
    local status = fields[i]:sub(1, 1)
    if status == "R" or status == "C" then
      if not fields[i + 2] then break end
      table.insert(files, { status = status, path = fields[i + 2], old = fields[i + 1] })
      i = i + 3
    else
      table.insert(files, { status = status, path = fields[i + 1] })
      i = i + 2
    end
  end
  for _, f in ipairs(files) do
    local c = counts[f.path] or {}
    f.added, f.deleted = c[1], c[2]
  end
  return files
end

function M:changed_files(base_ref, head_ref)
  return self:diff_files(base_ref, head_ref)
end

function M:merge_base(a, b)
  local r = self:run({ "merge-base", a, b })
  if not r.ok then return nil end
  return r.stdout[1]
end

function M:default_branch()
  local r = self:run({ "rev-parse", "--abbrev-ref", "origin/HEAD" })
  if r.ok and r.stdout[1] and r.stdout[1] ~= "origin/HEAD" then return r.stdout[1] end
  for _, b in ipairs({ "main", "master" }) do
    if self:rev_parse(b) then return b end
  end
  return nil
end

function M:branches()
  local refs = self:run({ "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes" }).stdout or {}
  local out = {}
  for _, r in ipairs(refs) do
    if r ~= "" and not r:match("/HEAD$") and r ~= "origin" then table.insert(out, r) end
  end
  return out
end

function M:current_branch()
  local r = self:run({ "branch", "--show-current" })
  if r.ok and r.stdout[1] and r.stdout[1] ~= "" then return r.stdout[1] end
  return nil
end

function M:parent(sha)
  return self:rev_parse(sha .. "^")
end

function M:empty_ref()
  return M.EMPTY_TREE
end

function M:recent_commits(n, start)
  local args = { "log", "-n", tostring(n), "--format=%h%x09%s" }
  if start then table.insert(args, start) end
  local log = self:run(args).stdout or {}
  return vim.tbl_filter(function(l) return l ~= "" end, log)
end

function M:working_head()
  return "HEAD"
end

function M:working_parent()
  return "HEAD"
end

function M:staged_refs()
  return "HEAD", ":"
end

-- A commit of the tracked files as they are now in the working tree, without
-- touching the worktree, index or refs.
function M:current_sha()
  local tree = self:snapshot()
  if not tree then return nil end
  local r = self:run({ "commit-tree", tree, "-p", "HEAD", "-m", "reviewr turn" })
  if r.code ~= 0 then return nil end
  return r.stdout[1]
end

function M:ref_get(ref)
  return self:rev_parse(ref)
end

function M:ref_set(ref, value)
  return self:run({ "update-ref", ref, value })
end

function M:ref_delete(ref)
  return self:run({ "update-ref", "-d", ref })
end

function M:ref_list(prefix)
  local r = self:run({ "for-each-ref", "--format=%(refname)", prefix })
  if not r.ok then return {} end
  local out = {}
  for _, l in ipairs(r.stdout) do
    if l ~= "" then table.insert(out, l) end
  end
  return out
end

function M:workspace_roots()
  local wt = self:run({ "worktree", "list", "--porcelain" })
  if not wt.ok then return nil end
  local roots = {}
  for _, l in ipairs(wt.stdout) do
    local path = l:match("^worktree (.+)$")
    if path then table.insert(roots, path) end
  end
  return roots
end

return M
