local M = {}

local STALE_LOCK_MS = 15 * 60 * 1000

function M.now_ms()
  local sec, usec = maki.uv.gettimeofday()
  return sec * 1000 + usec // 1000
end

local function path(...)
  return maki.fs.joinpath(maki.env.state_dir(), "autojournal", ...)
end

local function read_json(file)
  local text = maki.fs.read(file)
  local value = text and maki.json.decode(text, { luanil = { object = true, array = true } })
  return type(value) == "table" and value or nil
end

local function write_json(file, value)
  local dir = maki.fs.dirname(file)
  if not maki.fs.metadata(dir) then
    local ok, err = maki.fs.mkdir(dir, { parents = true })
    if not ok then
      return nil, err
    end
  end
  return maki.fs.atomic_write(file, assert(maki.json.encode(value)))
end

-- Records that a session did something.
function M.touch(sid)
  local file = path("activity", sid .. ".json")
  local now = M.now_ms()
  local snap = maki.session.read({ session = sid }) or {}
  local old = (snap.cwd and snap.title) and {} or read_json(file) or {}
  local ok, err = write_json(file, {
    touched_ms = now,
    cwd = snap.cwd or old.cwd,
    title = snap.title or old.title,
  })
  if not ok then
    maki.log.warn("autojournal: cannot record activity: " .. tostring(err))
  end
end

-- Sessions with activity newer than their cursor, oldest first.
function M.pending()
  local out = {}
  for _, e in ipairs(maki.fs.dir(path("activity")) or {}) do
    local sid = e[1]:match("^([%w_-]+)%.json$")
    local activity = sid and read_json(path("activity", e[1]))
    if activity and type(activity.touched_ms) == "number" then
      local cursor = read_json(path("cursor", e[1])) or {}
      if activity.touched_ms > (cursor.touched_ms or 0) then
        out[#out + 1] = {
          id = sid,
          touched_ms = activity.touched_ms,
          cursor_ms = cursor.touched_ms or 0,
          message_ms = cursor.message_ms or 0,
          cwd = activity.cwd,
          title = activity.title,
        }
      end
    end
  end
  table.sort(out, function(a, b)
    if a.touched_ms ~= b.touched_ms then
      return a.touched_ms < b.touched_ms
    end
    return a.id < b.id
  end)
  return out
end

function M.advance(sid, touched_ms, message_ms)
  return write_json(path("cursor", sid .. ".json"), { touched_ms = touched_ms, message_ms = message_ms })
end

-- Keeps the lock from looking stale during a long run.
function M.beat()
  maki.fs.atomic_write(path("lock", "beat"), "")
end

-- Whether a run holds the lock, here or in another Maki.
function M.locked()
  local dir = path("lock")
  local meta = maki.fs.metadata(maki.fs.joinpath(dir, "beat")) or maki.fs.metadata(dir)
  return meta ~= nil and (not meta.mtime or M.now_ms() - meta.mtime * 1000 < STALE_LOCK_MS)
end

function M.lock()
  local dir = path("lock")
  maki.fs.mkdir(path(), { parents = true })
  local ok, err = maki.fs.mkdir(dir)
  if not ok then
    if not maki.fs.metadata(dir) then
      return nil, "cannot create lock: " .. tostring(err)
    end
    if M.locked() then
      return nil, "another /journal run is in progress"
    end
    maki.fs.rm(dir, { recursive = true, force = true })
    ok, err = maki.fs.mkdir(dir)
    if not ok then
      return nil, "cannot create lock: " .. tostring(err)
    end
  end
  M.beat()
  return true
end

function M.unlock()
  maki.fs.rm(path("lock"), { recursive = true, force = true })
end

return M
