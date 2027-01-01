-- Use the same field definitions for constrained output and untrusted JSON.
-- Verification entries are test *specifications*. The provider has no field
-- for a successful execution, a command, a permission or a tool invocation.
local scope = require('llmfe.scope')
local lookup = require('llmfe.lookup')
local M = {}

local function enum(...)
  return { type = 'string', enum = { ... } }
end

local function object(properties)
  local required = vim.tbl_keys(properties)
  table.sort(required)
  return { type = 'object', properties = properties, required = required, additionalProperties = false }
end

local function list(spec) return { type = 'array', items = spec } end
local str, int = { type = 'string' }, { type = 'integer' }
local location = { path = str, line = int, last = int, evidence = str, correction = str }
local extra = {
  status = enum('complete', 'partial', 'blocked', 'invalid', 'unverified'),
  risk = enum('low', 'high', 'uncertain'),
  findings = list(object(vim.tbl_extend('force', location, {
    severity = enum('error', 'warning', 'info'),
    cause = str,
    consequence = str,
  }))),
  required_targets = list(object(vim.tbl_extend('force', location, { dependency = str }))),
  assumptions = list(str),
  questions = list(str),
  verification = list(object({
    requirement = str,
    target = str,
    condition = str,
    kind = enum('behavior', 'precondition', 'postcondition', 'invariant', 'state', 'side_effect',
      'ownership', 'lifetime', 'mutation', 'initialization', 'failure', 'concurrency',
      'boundary', 'compatibility', 'regression', 'performance', 'simplification'),
    example = str,
    expected = str,
  })),
}

local function schema(explore)
  local fields = vim.tbl_extend('force', extra, {
    edits = list(object({ target = str, before = str, after = str })),
  })
  if explore then
    fields.queries = list(object({
      op = enum('list', 'find', 'read', 'expand', 'search', 'references', 'definition', 'declaration',
        'implementation', 'consumers', 'dependencies', 'history'),
      path = str, query = str, line = int, count = int, offset = int,
    }))
  end
  return object(fields)
end

local explore_schema, direct_schema = schema(true), schema(false)
function M.schema(ids, explore)
  local session = explore and explore_schema or direct_schema
  local turn = vim.deepcopy(session)
  turn.properties.edits.items.properties.target = { type = 'string', enum = ids }
  local checks = vim.list_extend({}, ids)
  checks[#checks + 1] = ''
  turn.properties.verification.items.properties.target = { type = 'string', enum = checks }
  return turn, session
end

local function valid(value, spec)
  if spec.type == 'array' then
    if not vim.islist(value) then return false end
    for _, entry in ipairs(value) do
      if not valid(entry, spec.items) then return false end
    end
    return true
  elseif spec.type == 'object' then
    if type(value) ~= 'table' or vim.tbl_count(value) ~= #spec.required then return false end
    for field, child in pairs(spec.properties) do
      if not valid(value[field], child) then return false end
    end
    if value.line then
      if value.last < value.line or value.path:find('%c') then return false end
      if value.path ~= '' and scope.excluded(value.path, {}) then return false end
      if not value.evidence:find('%S') or not value.correction:find('%S') then return false end
      if value.dependency and (value.path == '' or not value.dependency:find('%S')) then return false end
      if value.cause and (not value.cause:find('%S') or not value.consequence:find('%S')) then return false end
    elseif not value.requirement:find('%S') or not value.condition:find('%S') then
      return false
    end
    return true
  elseif spec.type == 'integer' then
    return type(value) == 'number' and value >= 1 and value % 1 == 0
  end
  return type(value) == 'string' and scope.is_text(value)
    and not value:find('[%z\1-\8\11-\31\127]') and (not spec.enum or vim.tbl_contains(spec.enum, value))
end

-- Some providers treat the schema as guidance. A test may describe a
-- read-only caller, but only an approved ID can bind it to a specific edit.
-- Never resolve a provider-supplied path on disk or use it for edit access.
local function verification(entries, targets, meta)
  local criteria, ids, paths = {}, {}, {}
  meta.verification = criteria
  if not vim.islist(entries) then
    meta.invalid_verification = true
    return
  end
  if #entries == 0 then return end
  for _, t in ipairs(targets or {}) do
    ids[t.id] = true
    local path = t.relative
    if path and path ~= '' then
      -- Multiple sanctioned ranges in a single file cannot be disambiguated by name.
      paths[path] = paths[path] == nil and t.id or false
    end
  end
  for _, entry in ipairs(entries) do
    if valid(entry, extra.verification.items) then
      local item = vim.tbl_extend('force', {}, entry)
      if targets and item.target ~= '' and not ids[item.target] then
        item.target = paths[item.target] or ''
        if item.target == '' then
          meta.unmapped = meta.unmapped or {}
          -- Keep the original label for the transcript only.
          meta.unmapped[#criteria + 1] = entry.target
        end
      end
      criteria[#criteria + 1] = item
    else
      meta.invalid_verification = true
    end
  end
end

function M.decode(output, targets)
  if type(output) == 'string' then
    local ok, decoded = pcall(vim.json.decode, output)
    if not ok then return nil, 'json' end
    output = decoded
  end
  if type(output) ~= 'table' then return nil, 'schema' end
  local envelope = { queries = output.queries, edits = output.edits }
  local meta = {}
  for key, value in pairs(output) do
    if key == 'verification' then
      verification(value, targets, meta)
    elseif key ~= 'edits' and key ~= 'queries' then
      if not extra[key] or not valid(value, extra[key]) then return nil, 'schema' end
      meta[key] = value
    end
  end
  if envelope.edits == nil and (next(meta) or envelope.queries) then envelope.edits = {} end
  if not vim.islist(envelope.edits) then return nil, 'schema' end
  local result, err = lookup.decode(envelope)
  if not result then return nil, err end
  if result.queries and meta.required_targets and #meta.required_targets > 0 then return nil, 'schema' end
  return vim.tbl_extend('force', result, meta)
end

return M
