-- reviewr.jj: jujutsu backend
local config = require("reviewr.config")
local Git = require("reviewr.git")

local M = {}
M.__index = M

local function timeout()
  return (config.get().jj and config.get().jj.timeout_ms) or (config.get().git and config.get().git.timeout_ms) or 20000
end

local function run(cwd, args)
  local cmd = { "jj" }
  vim.list_extend(cmd, args or {})
  local ok, res = pcall(function() return vim.system(cmd, { cwd = cwd }):wait(timeout()) end)
  if not ok then res = { code = -1, stdout = "", stderr = tostring(res) } end
  local code = res.code or -1
  return { ok = code == 0, code = code, stdout = Git.lines(res.stdout), stderr = Git.lines(res.stderr),
    raw_stdout = res.stdout or "" }
end

local function normalize(id)
  if id:match("^0+$") then return Git.EMPTY_TREE end
  return id
end

local function is_commit_id(rev)
  return type(rev) == "string" and #rev == 40 and rev:match("^[0-9a-f]+$") ~= nil
end

local function resolve_ids(cwd, rev)
  if type(rev) ~= "string" or rev == "" then return {} end
  local r = run(cwd, { "log", "--no-graph", "-r", rev, "-T", 'commit_id ++ "\\n"' })
  if not r.ok then return {} end
  local seen, ids = {}, {}
  for _, l in ipairs(r.stdout) do
    l = vim.trim(l)
    if l ~= "" then
      local id = normalize(l)
      if not seen[id] then
        seen[id] = true
        table.insert(ids, id)
      end
    end
  end
  return ids
end

local function resolve(cwd, rev)
  if is_commit_id(rev) then return normalize(rev) end
  local ids = resolve_ids(cwd, rev)
  if #ids ~= 1 then return nil end
  return ids[1]
end

local function read_text(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function git_dir(repo)
  local repo_path = repo .. "/.jj/repo"
  local st = vim.uv.fs_stat(repo_path)
  if not st then return nil end
  local repo_dir
  if st.type == "directory" then
    repo_dir = repo_path
  else
    local rel = read_text(repo_path)
    if not rel then return nil end
    rel = vim.trim(rel)
    if rel == "" then return nil end
    repo_dir = rel:match("^/") and rel or (repo .. "/.jj/" .. rel)
  end
  local store = vim.fs.normalize(repo_dir) .. "/store"
  local target = read_text(store .. "/git_target")
  if not target then return nil end
  target = vim.trim(target)
  if target == "" then return nil end
  return vim.fs.normalize(target:match("^/") and target or (store .. "/" .. target))
end

function M.root(cwd)
  local r = run(cwd or vim.fn.getcwd(), { "root" })
  if not r.ok or not r.stdout[1] then return nil end
  return r.stdout[1]
end

function M.new(repo)
  local dir = git_dir(repo)
  return setmetatable({ cwd = repo, git = dir and Git.for_store(dir) or nil }, M)
end

function M:rev_parse(rev)
  return resolve(self.cwd, rev)
end

function M:resolve_commit(rev)
  local ids = resolve_ids(self.cwd, rev)
  if #ids ~= 1 then return nil end
  return ids[1]
end

function M:read_file(ref, path)
  if ref == ":" or not self.git then return {} end
  local id = resolve(self.cwd, ref)
  if not id or id == Git.EMPTY_TREE then return {} end
  return self.git:read_file(id, path)
end

function M:snapshot()
  return resolve(self.cwd, "@")
end

function M:changed_files(base_ref, head_ref)
  if head_ref == ":" or not self.git then return {} end
  local base = resolve(self.cwd, base_ref)
  if not base then return {} end
  local head = head_ref and resolve(self.cwd, head_ref) or self:snapshot()
  if not head then return {} end
  return self.git:diff_files(base, head)
end

function M:default_branch()
  local root = self:rev_parse("root()")
  local trunk = self:rev_parse("trunk()")
  if trunk and trunk ~= root then return "trunk()" end
  for _, b in ipairs({ "main", "master" }) do
    if self:rev_parse(b) then return b end
  end
  return nil
end

function M:branches()
  local r = run(self.cwd, { "bookmark", "list", "--all-remotes", "-T",
    'if(remote == "git", "", name ++ if(remote, "@" ++ remote, "") ++ "\\n")' })
  if not r.ok then return {} end
  local out = {}
  for _, l in ipairs(r.stdout) do
    local name = vim.trim(l)
    if name ~= "" then table.insert(out, name) end
  end
  return out
end

function M:current_branch()
  local r = run(self.cwd, { "log", "--no-graph", "-r", "@", "-T",
    'local_bookmarks.map(|b| b.name()).join("\\n") ++ "\\n"' })
  if not r.ok then return nil end
  for _, l in ipairs(r.stdout) do
    if l ~= "" then return l end
  end
  return nil
end

function M:merge_base(a, b)
  local ids = resolve_ids(self.cwd, "fork_point((" .. a .. ") | (" .. b .. "))")
  if #ids == 0 then return nil end
  return ids[1]
end

function M:working_head()
  return "@"
end

function M:parent(sha)
  if not self.git then return nil end
  return self.git:parent(sha)
end

function M:empty_ref()
  return Git.EMPTY_TREE
end

function M:recent_commits(n)
  if not self.git then return {} end
  local head = self:snapshot()
  if not head then return {} end
  return self.git:recent_commits(n, head)
end

function M:staged_refs()
  return nil, "jj has no staging area; use uncommitted"
end

function M:working_parent()
  local ids = resolve_ids(self.cwd, "@-")
  if #ids ~= 1 then
    return nil, "the working copy is a merge commit; use the branch or commit view"
  end
  return "@-"
end

function M:current_sha()
  return self:snapshot()
end

function M:ref_get(ref)
  if not self.git then return nil end
  return self.git:ref_get(ref)
end

function M:ref_set(ref, value)
  if not self.git then
    return { ok = false, code = -1, stdout = {}, stderr = { "jj repository has no git store" } }
  end
  return self.git:ref_set(ref, value)
end

function M:ref_delete(ref)
  if not self.git then
    return { ok = false, code = -1, stdout = {}, stderr = { "jj repository has no git store" } }
  end
  return self.git:ref_delete(ref)
end

function M:ref_list(prefix)
  if not self.git then return {} end
  return self.git:ref_list(prefix)
end

function M:workspace_roots()
  local r = run(self.cwd, { "workspace", "list", "-T", 'root ++ "\\n"' })
  if not r.ok then return nil end
  local roots = {}
  for _, l in ipairs(r.stdout) do
    if l ~= "" then table.insert(roots, l) end
  end
  return roots
end

return M
