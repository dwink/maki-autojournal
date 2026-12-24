-- A fake `maki` with an in-memory file system, just large enough for the tests.
local M = {}

local ARRAY = {}
local NIL = setmetatable({}, { __name = "NIL" })

local function is_array(t)
  return getmetatable(t) == ARRAY or #t > 0
end

local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function encode(v)
  if v == NIL or v == nil then
    return "null"
  elseif type(v) == "string" then
    return '"' .. v:gsub('[%c"\\]', function(c)
      return ESCAPES[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
  elseif type(v) ~= "table" then
    return tostring(v)
  end
  local parts = {}
  if is_array(v) then
    for i, x in ipairs(v) do
      parts[i] = encode(x)
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  for k, x in pairs(v) do
    parts[#parts + 1] = encode(tostring(k)) .. ":" .. encode(x)
  end
  table.sort(parts)
  return "{" .. table.concat(parts, ",") .. "}"
end

local UNESCAPES = { n = "\n", r = "\r", t = "\t", b = "\b", f = "\f" }

local function decode(s, luanil)
  local pos = 1
  local value

  local function ws()
    pos = s:find("%S", pos) or #s + 1
  end
  local function expect(c)
    ws()
    if s:sub(pos, pos) ~= c then
      error("expected " .. c .. " at " .. pos, 0)
    end
    pos = pos + 1
  end
  local function peek()
    ws()
    return s:sub(pos, pos)
  end
  local function str()
    expect('"')
    local out = {}
    while true do
      local c = s:sub(pos, pos)
      pos = pos + 1
      if c == "" then
        error("unterminated string", 0)
      elseif c == '"' then
        return table.concat(out)
      elseif c == "\\" then
        local e = s:sub(pos, pos)
        pos = pos + 1
        if e == "u" then
          out[#out + 1] = utf8.char(tonumber(s:sub(pos, pos + 3), 16))
          pos = pos + 4
        else
          out[#out + 1] = UNESCAPES[e] or e
        end
      else
        out[#out + 1] = c
      end
    end
  end

  function value()
    local c = peek()
    if c == '"' then
      return str()
    elseif c == "{" or c == "[" then
      local close = c == "{" and "}" or "]"
      local t = setmetatable({}, c == "[" and ARRAY or nil)
      pos = pos + 1
      if peek() == close then
        pos = pos + 1
        return t
      end
      while true do
        local k = #t + 1
        if c == "{" then
          k = str()
          expect(":")
        end
        t[k] = value()
        if peek() == close then
          pos = pos + 1
          return t
        end
        expect(",")
      end
    end
    local word = s:match("^[%w%.%+%-]+", pos)
    if not word then
      error("unexpected input at " .. pos, 0)
    end
    pos = pos + #word
    if word == "null" then
      if luanil then
        return nil
      end
      return NIL
    elseif word == "true" or word == "false" then
      return word == "true"
    end
    return tonumber(word) or error("bad literal " .. word, 0)
  end

  local v = value()
  ws()
  if pos <= #s then
    error("trailing input", 0)
  end
  return v
end

local function validate(schema, v, at, errs)
  local t = type(v)
  if t == "table" then
    t = v == NIL and "null" or is_array(v) and "array" or "object"
  end
  if schema.type and schema.type ~= t then
    errs[#errs + 1] = at .. " is not " .. schema.type
    return
  end
  if schema.enum then
    local ok = false
    for _, e in ipairs(schema.enum) do
      ok = ok or e == v
    end
    if not ok then
      errs[#errs + 1] = at .. " is not one of the options"
    end
  end
  if schema.minLength and #v < schema.minLength then
    errs[#errs + 1] = at .. " is too short"
  end
  for _, k in ipairs(schema.required or {}) do
    if v[k] == nil then
      errs[#errs + 1] = at .. "/" .. k .. " is required"
    end
  end
  for k, sub in pairs(schema.properties or {}) do
    if v[k] ~= nil then
      validate(sub, v[k], at .. "/" .. k, errs)
    end
  end
  if schema.items then
    for i, x in ipairs(v) do
      validate(schema.items, x, at .. "/" .. i, errs)
    end
  end
end

local function deepcopy(v)
  if type(v) ~= "table" or v == NIL then
    return v
  end
  local out = setmetatable({}, getmetatable(v))
  for k, x in pairs(v) do
    out[k] = deepcopy(x)
  end
  return out
end

M.encode, M.decode = encode, decode

-- `h.now` is the clock in ms, `h.sessions` the stored sessions, `h.reply` the
-- model: function(prompt, nth prompt in this agent session, opts) -> text, err.
function M.new()
  local h = {
    now = 0,
    files = {},
    dirs = { ["/"] = true, ["/state"] = true, ["/home"] = true },
    mtimes = {},
    sessions = {},
    prompts = {},
    opened = {},
    closed = 0,
    chat = {},
    notices = {},
    logs = {},
    tiers = { compaction = "p/compact", weak = "p/weak" },
    fail_write = {},
    autocmds = {},
    commands = {},
  }

  local function parent(p)
    local d = p:match("^(.*)/[^/]+$")
    return d == "" and "/" or d
  end

  local maki = { NIL = NIL, deepcopy = deepcopy }

  maki.fs = {
    joinpath = function(...)
      return table.concat({ ... }, "/")
    end,
    dirname = parent,
    basename = function(p)
      return p:match("([^/]+)/*$")
    end,
    read = function(p)
      if h.files[p] then
        return h.files[p]
      end
      return nil, "No such file or directory (os error 2)"
    end,
    atomic_write = function(p, text)
      if h.fail_write[p] then
        return nil, "disk full"
      end
      if not h.dirs[parent(p)] then
        return nil, "no parent directory for " .. p
      end
      h.files[p], h.mtimes[p] = text, h.now / 1000
      return true
    end,
    metadata = function(p)
      if h.files[p] or h.dirs[p] then
        return { is_file = h.files[p] ~= nil, is_dir = h.dirs[p] ~= nil, mtime = h.mtimes[p] or 0 }
      end
      return nil
    end,
    dir = function(p)
      if not h.dirs[p] then
        return nil, "cannot read " .. p
      end
      local out = {}
      for f in pairs(h.files) do
        if parent(f) == p then
          out[#out + 1] = { f:match("[^/]+$"), "file" }
        end
      end
      return out
    end,
    mkdir = function(p, opts)
      if opts and opts.parents then
        while p and p ~= "/" do
          h.dirs[p], h.mtimes[p] = true, h.mtimes[p] or h.now / 1000
          p = parent(p)
        end
        return true
      end
      if h.dirs[p] then
        return nil, "File exists (os error 17)"
      end
      h.dirs[p], h.mtimes[p] = true, h.now / 1000
      return true
    end,
    rm = function(p)
      for _, set in ipairs({ h.files, h.dirs, h.mtimes }) do
        local gone = {}
        for f in pairs(set) do
          if f == p or f:sub(1, #p + 1) == p .. "/" then
            gone[#gone + 1] = f
          end
        end
        for _, f in ipairs(gone) do
          set[f] = nil
        end
      end
      return true
    end,
  }

  maki.env = {
    state_dir = function()
      return "/state"
    end,
  }
  maki.uv = {
    os_homedir = function()
      return "/home"
    end,
    gettimeofday = function()
      return h.now // 1000, h.now % 1000 * 1000
    end,
  }

  maki.json = {
    encode = function(v)
      return encode(v)
    end,
    decode = function(s, opts)
      local ok, v = pcall(decode, s, opts and opts.luanil)
      if ok then
        return v
      end
      return nil, v
    end,
    schema_validator = function(schema)
      return {
        validate = function(_, v)
          local errs = {}
          validate(schema, v, "", errs)
          return #errs > 0 and errs or nil
        end,
      }
    end,
  }

  local function log(level)
    return function(msg)
      h.logs[#h.logs + 1] = level .. ": " .. msg
    end
  end
  maki.log = { info = log("info"), warn = log("warn"), error = log("error"), debug = log("debug") }
  maki.notify = function(msg)
    h.notices[#h.notices + 1] = msg
  end
  maki.ui = {
    chat_item = function(item)
      h.chat[#h.chat + 1] = deepcopy(item)
    end,
  }

  local function find(opts, f)
    local s = h.sessions[opts.session]
    if not s then
      return nil, "not found: " .. opts.session
    end
    if s.err then
      return nil, s.err
    end
    return f(s)
  end
  maki.session = {
    current = function()
      return "FOCUSED"
    end,
    live = function()
      return h.owner_closed and {} or { { id = "FOCUSED" } }
    end,
    read = function(opts)
      return find(opts, function(s)
        return { id = opts.session, cwd = s.cwd, title = s.title }
      end)
    end,
    windows = function(opts)
      return find(opts, function(s)
        local out = { { id = "current", kind = "current" } }
        for i = #(s.archives or {}), 1, -1 do
          out[#out + 1] = { id = tostring(i), kind = s.archives[i].kind or "compaction" }
        end
        return out
      end)
    end,
    subagents = function(opts)
      return find(opts, function(s)
        return deepcopy(s.subagents and s.subagents[opts.window] or {})
      end)
    end,
    messages = function(opts)
      return find(opts, function(s)
        return deepcopy(opts.window == "current" and s.messages or s.archives[tonumber(opts.window)])
      end)
    end,
  }

  maki.model = {
    get = function()
      return { provider = "p", spec = "p/main" }
    end,
    tier = function(name)
      return h.tiers[name] and { spec = h.tiers[name] }
    end,
  }
  maki.agent = {
    session = function(opts)
      if h.owner_closed then
        return nil, "session not live: " .. opts.session
      end
      h.opened[#h.opened + 1] = opts
      local nth = 0
      return {
        prompt = function(_, text)
          nth = nth + 1
          h.prompts[#h.prompts + 1] = text
          local reply, err = h.reply(text, nth, opts)
          return reply and { text = reply }, err
        end,
        close = function()
          h.closed = h.closed + 1
        end,
      }
    end,
  }

  maki.async = {
    spawn = function(fn)
      fn()
    end,
  }
  maki.api = {
    register_options = function(spec)
      local out = {}
      for k, v in pairs(spec) do
        out[k] = v.default
      end
      for k, v in pairs(h.options or {}) do
        out[k] = v
      end
      return out
    end,
    create_autocmd = function(events, opts)
      for _, e in ipairs(type(events) == "table" and events or { events }) do
        h.autocmds[e] = opts.callback
      end
    end,
    register_command = function(spec)
      h.commands[spec.name] = spec.handler
    end,
  }

  function h.fire(event, data)
    h.autocmds[event]({ event = event, data = data })
  end

  function h.journal(args)
    local fargs = {}
    for word in (args or ""):gmatch("%S+") do
      fargs[#fargs + 1] = word
    end
    h.commands["/journal"]({ args = args or "", fargs = fargs })
    local last = h.chat[#h.chat] or {}
    return last.status, last.detail
  end

  function h.load()
    _G.maki = maki
    dofile("plugin/autojournal.lua")
    return h
  end

  h.maki = maki
  return h
end

return M
