local digest = require("autojournal.digest")
local items = require("autojournal.items")
local location = require("autojournal.location")
local render = require("autojournal.render")
local summarize = require("autojournal.summarize")
local tracker = require("autojournal.tracker")

local M = {}

local TAG_FILES = 60

-- nil and no error means the file does not exist.
local function read_existing(file)
  if not maki.fs.metadata(file) then
    return nil
  end
  return maki.fs.read(file)
end

local function ensure_dir(dir)
  if not maki.fs.metadata(dir) then
    assert(maki.fs.mkdir(dir, { parents = true }))
  end
end

local function project_of(cwd)
  local name = cwd and maki.fs.basename(cwd)
  return name and name ~= "" and name or "unknown"
end

-- Whether the chat that started the run still exists. Summary tasks end with it.
function M.is_live(owner)
  local live = maki.session.live()
  if not live then
    return true
  end
  for _, s in ipairs(live) do
    if s.id == owner then
      return true
    end
  end
  return false
end

local Run = {}
Run.__index = Run

function Run:file(...)
  return maki.fs.joinpath(self.dir, ...)
end

function Run:load_store()
  local text, err = read_existing(self:file(".autojournal", "items.json"))
  if err then
    error("cannot read items.json: " .. err, 0)
  end
  if not text then
    return items.empty()
  end
  local store = maki.json.decode(text, { luanil = { object = true, array = true } })
  if type(store) ~= "table" or type(store.items) ~= "table" or type(store.next_id) ~= "number" then
    error("items.json is damaged; fix or remove " .. self:file(".autojournal", "items.json"), 0)
  end
  return store
end

function Run:save_store(store)
  local ok, err = maki.fs.atomic_write(self:file(".autojournal", "items.json"), assert(maki.json.encode(store)))
  if not ok then
    error("cannot write items.json: " .. tostring(err), 0)
  end
  self.store = store
end

-- Every open list on disk. OPEN.md is the single list older versions wrote.
function Run:open_lists()
  local names = { "OPEN.md" }
  for _, e in ipairs(maki.fs.dir(self:file("open")) or {}) do
    if e[1]:match("%.md$") then
      names[#names + 1] = "open/" .. e[1]
    end
  end
  local out = {}
  for _, name in ipairs(names) do
    local text, err = read_existing(self:file(name))
    if err then
      error("cannot read " .. name .. ": " .. err, 0)
    end
    if text and render.is_open_list(text) then
      out[#out + 1] = { name = name, text = text }
    end
  end
  return out
end

-- Closes in `store` what is ticked in `lists`. Returns how many.
local function read_ticks(store, lists)
  local n, today = 0, digest.date_of(tracker.now_ms())
  for _, list in ipairs(lists) do
    n = n + items.import_ticks(store, list.text, today)
  end
  return n
end

function Run:import_ticks()
  local lists = self:open_lists()
  local store = maki.deepcopy(self.store)
  local n = read_ticks(store, lists)
  if n > 0 then
    self:save_store(store)
    self.closed = self.closed + n
  end
  return lists
end

function Run:write_open()
  local old = self:import_ticks()
  local files, count = render.open_lists(self.store)
  ensure_dir(self:file("open"))
  for name, text in pairs(files) do
    local ok, err = maki.fs.atomic_write(self:file("open", name), text)
    if not ok then
      error("cannot write open/" .. name .. ": " .. tostring(err), 0)
    end
  end
  for _, list in ipairs(old) do
    if not files[list.name:match("^open/(.+)$")] then
      local ok, err = maki.fs.rm(self:file(list.name), { force = true })
      if not ok then
        error("cannot remove " .. list.name .. ": " .. tostring(err), 0)
      end
    end
  end
  self.open = count
end

function Run:left_open(session, date)
  local out = {}
  for i, item in ipairs(items.snapshot(self.store, session, date)) do
    out[i] = item.text
  end
  return out
end

-- Takes items closed on a day out of the blocks already written for that day.
-- Today is always checked, so a tick is applied even if an earlier run failed here.
function Run:refresh_days()
  self.closed_on[digest.date_of(tracker.now_ms())] = true
  local days = {}
  for _, item in ipairs(self.store.items) do
    if item.closed and self.closed_on[item.closed] then
      days[item.closed] = days[item.closed] or {}
      days[item.closed][item.session] = true
    end
  end
  for date, sessions in pairs(days) do
    local file = self:file(date .. ".md")
    local old, err = read_existing(file)
    if err then
      error("cannot read " .. date .. ".md: " .. err, 0)
    end
    if old then
      local text = old
      for session in pairs(sessions) do
        text = render.set_left_open(text, session, self:left_open(session, date))
      end
      if text ~= old then
        local ok, write_err = maki.fs.atomic_write(file, text)
        if not ok then
          error("cannot write " .. date .. ".md: " .. tostring(write_err), 0)
        end
      end
    end
  end
end

function Run:load_tags()
  local names = {}
  for _, e in ipairs(maki.fs.dir(self.dir) or {}) do
    if e[1]:match("^%d%d%d%d%-%d%d%-%d%d%.md$") then
      names[#names + 1] = e[1]
    end
  end
  table.sort(names, function(a, b)
    return a > b
  end)
  self.tags, self.seen_tags = {}, {}
  for i = 1, math.min(#names, TAG_FILES) do
    self:add_tags(render.tags(maki.fs.read(self:file(names[i])) or ""))
  end
end

function Run:add_tags(tags)
  for _, tag in ipairs(tags) do
    if not tag:match("^project/") and not self.seen_tags[tag] then
      self.seen_tags[tag] = true
      self.tags[#self.tags + 1] = tag
    end
  end
end

function Run:write_day(meta, text)
  local result, err, stop = summarize.run(self.owner, self.spec, {
    date = meta.date,
    project = meta.project,
    title = meta.title,
    digest = text,
    known_tags = self.tags,
    open_items = items.open_for_project(self.store, meta.project),
    closed_items = items.closed_for_session(self.store, meta.session),
  })
  if not result then
    if err:match("^session not live") or not M.is_live(self.owner) then
      self.stopped = true
      error("the chat that ran /journal was closed; run it again for the remaining days", 0)
    end
    self.stopped = stop
    error(err, 0)
  end

  local file = self:file(meta.date .. ".md")
  local existing, read_err = read_existing(file)
  if read_err then
    error("cannot read " .. meta.date .. ".md: " .. read_err, 0)
  end

  local store = maki.deepcopy(self.store)
  local closed = items.apply(store, meta, result)
  self:save_store(store)
  self.closed = self.closed + closed
  if closed > 0 then
    self.closed_on[meta.date] = true
  end

  local block = render.block({
    session = meta.session,
    project = meta.project,
    title = meta.title,
    tags = result.tags,
    summary = result.summary,
    done = result.done,
    decisions = result.decisions,
    left_open = self:left_open(meta.session, meta.date),
  })
  local ok, write_err = maki.fs.atomic_write(file, render.upsert(existing, meta.date, meta.session, block))
  if not ok then
    error("cannot write " .. meta.date .. ".md: " .. tostring(write_err), 0)
  end
  self:add_tags(result.tags)
  self.written = self.written + 1
end

-- Queues one job per unjournaled day of a session.
function Run:load_session(entry, jobs)
  local windows, err = maki.session.windows({ session = entry.id })
  local transcripts = {}
  local complete = windows ~= nil
  for _, window in ipairs(windows or {}) do
    -- A rewind archive holds turns the user undid; the kept ones are in the other windows.
    if window.kind ~= "rewind" then
      local messages
      messages, err = maki.session.messages({ session = entry.id, window = window.id })
      if not messages then
        complete = false
        break
      end
      local subagents, sub_err = maki.session.subagents({ session = entry.id, window = window.id })
      if not subagents then
        maki.log.warn("autojournal: subagents of session " .. entry.id .. ": " .. tostring(sub_err))
      end
      for _, sub in ipairs(subagents or {}) do
        for _, msg in ipairs(digest.subagent_edits(sub.messages)) do
          messages[#messages + 1] = msg
        end
      end
      transcripts[#transcripts + 1] = messages
    end
  end
  if not complete then
    if tostring(err):match("^not found") then
      self.missing = self.missing + 1
      maki.log.warn("autojournal: session " .. entry.id .. " was deleted before it was summarised")
      assert(tracker.advance(entry.id, entry.touched_ms, entry.message_ms))
      return
    end
    error("cannot read transcript: " .. tostring(err), 0)
  end

  local snap = maki.session.read({ session = entry.id }) or {}
  local title = digest.one_line(snap.title or entry.title or "")
  title = title:gsub("<!%-%-", ""):gsub("%-%->", "")
  title = title ~= "" and title or "Untitled session"
  local project = project_of(snap.cwd or entry.cwd)

  local messages = digest.merge(transcripts)
  local names = digest.index(messages)
  local last_job
  for _, day in ipairs(digest.days(messages, entry.message_ms)) do
    local text = digest.render(day.messages, names, self.max_chars)
    if text then
      last_job = {
        entry = entry,
        meta = { session = entry.id, project = project, title = title, date = day.date },
        text = text,
        last_ms = day.messages[#day.messages].created_at,
      }
      jobs[#jobs + 1] = last_job
    end
  end

  local last = messages[#messages]
  local seen = math.max(entry.message_ms, last and last.created_at or 0)
  if last_job then
    last_job.seen_ms = seen
  else
    assert(tracker.advance(entry.id, entry.touched_ms, seen))
  end
end

function Run:day(job)
  self:write_day(job.meta, job.text)
  local entry = job.entry
  if job.seen_ms then
    assert(tracker.advance(entry.id, entry.touched_ms, job.seen_ms))
  else
    -- The old touched_ms keeps the session pending for its remaining days.
    assert(tracker.advance(entry.id, entry.cursor_ms, job.last_ms))
  end
end

function Run:try(entry, fn, ...)
  local ok, err = pcall(fn, self, ...)
  if not ok then
    entry.failed = true
    self.failed = self.failed + 1
    self.first_error = self.first_error or tostring(err)
    maki.log.error("autojournal: session " .. entry.id .. ": " .. tostring(err))
  end
end

function Run:all(report)
  ensure_dir(self:file(".autojournal"))
  self.store = self:load_store()
  self:import_ticks()

  local jobs = {}
  for _, entry in ipairs(tracker.pending()) do
    tracker.beat()
    self:try(entry, self.load_session, entry, jobs)
  end
  if #jobs > 0 then
    self.spec = summarize.model_spec(self.model)
    self:load_tags()
  end
  -- Across sessions, so work that finishes an item is read after the work that opened it.
  table.sort(jobs, function(a, b)
    if a.meta.date ~= b.meta.date then
      return a.meta.date < b.meta.date
    end
    if a.last_ms ~= b.last_ms then
      return a.last_ms < b.last_ms
    end
    return a.entry.id < b.entry.id
  end)
  for i, job in ipairs(jobs) do
    if not job.entry.failed then
      local meta = job.meta
      report(i .. "/" .. #jobs .. " " .. meta.project .. ": " .. meta.title .. " (" .. meta.date .. ")")
      tracker.beat()
      self:try(job.entry, self.day, job)
    end
    if self.stopped then
      break
    end
  end
  self:write_open()
  self:refresh_days()
end

function Run:summary()
  local text = string.format(
    "%d written, %d failed, %d open, %d closed",
    self.written,
    self.failed,
    self.open,
    self.closed
  )
  if self.missing > 0 then
    text = text .. string.format(", %d deleted sessions skipped", self.missing)
  end
  text = text .. " - " .. self.shown_dir
  if self.first_error then
    text = text .. " (" .. digest.one_line(self.first_error) .. ")"
  end
  return text
end

local function plural(n, word)
  return n .. " " .. word .. (n == 1 and "" or "s")
end

-- One line on what the next run would do. Reads only, and calls no model.
function M.status(opts)
  local shown_dir, dir_err = location.journal(opts)
  if not shown_dir then
    error(dir_err, 0)
  end
  local run = setmetatable({ dir = location.expand(shown_dir) }, Run)
  local store = run:load_store()
  local ticked = read_ticks(store, run:open_lists())
  local kinds = { incomplete = 0, decision = 0 }
  for _, item in ipairs(store.items) do
    if not item.closed then
      kinds[item.kind] = kinds[item.kind] + 1
    end
  end

  local pending = tracker.pending()
  local projects, seen = {}, {}
  for _, entry in ipairs(pending) do
    local project = project_of(entry.cwd)
    if not seen[project] then
      seen[project] = true
      projects[#projects + 1] = project
    end
  end
  table.sort(projects)

  local text = tracker.locked() and "run in progress, " or ""
  text = text .. plural(#pending, "session") .. " to journal"
  if #pending > 0 then
    text = text .. " (" .. table.concat(projects, ", ") .. ")"
  end
  text = text .. ", " .. kinds.incomplete .. " incomplete, " .. plural(kinds.decision, "open decision")
  if ticked > 0 then
    text = text .. ", " .. ticked .. " ticked to close"
  end
  return text .. " - " .. shown_dir
end

-- Runs one journal pass. `report` gets a line of progress text.
-- Returns whether everything succeeded and a one-line result.
function M.start(opts, owner, report)
  local shown_dir, dir_err = location.journal(opts)
  if not shown_dir then
    return false, dir_err
  end
  local run = setmetatable({
    owner = owner,
    dir = location.expand(shown_dir),
    shown_dir = shown_dir,
    model = opts.model,
    max_chars = opts.max_digest_chars,
    written = 0,
    failed = 0,
    closed = 0,
    closed_on = {},
    open = 0,
    missing = 0,
  }, Run)

  local locked, lock_err = tracker.lock()
  if not locked then
    return false, lock_err
  end
  local ok, err = pcall(run.all, run, report)
  tracker.unlock()
  if not ok then
    maki.log.error("autojournal: " .. tostring(err))
    return false, tostring(err)
  end
  return run.failed == 0, run:summary()
end

return M
