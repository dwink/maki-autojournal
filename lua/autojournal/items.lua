local digest = require("autojournal.digest")

local M = {}

local RECENTLY_CLOSED = 30

function M.empty()
  return { version = 1, next_id = 1, items = {} }
end

local function same_text(a, b)
  local function norm(s)
    return (s:lower():gsub("[%s%p]+", " "):gsub("^ ", ""):gsub(" $", ""))
  end
  return norm(a) == norm(b)
end

function M.close(store, id, date, by)
  for _, item in ipairs(store.items) do
    if item.id == id and not item.closed then
      item.closed = date
      item.closed_by = by
      return true
    end
  end
  return false
end

-- Closes every item ticked in OPEN.md. Returns how many were closed.
function M.import_ticks(store, open_md, date)
  local n = 0
  for line in open_md:gmatch("[^\r\n]+") do
    if line:match("^%s*[-*+] %[[xX]%]") then
      local id = line:match("<!%-%- aj:item (%S+) %-%->")
      if id and M.close(store, id, date, "user") then
        n = n + 1
      end
    end
  end
  return n
end

function M.open_for_project(store, project)
  local out = {}
  for _, item in ipairs(store.items) do
    if item.project == project and not item.closed then
      out[#out + 1] = item
    end
  end
  return out
end

function M.closed_for_session(store, sid)
  local out = {}
  for i = #store.items, 1, -1 do
    local item = store.items[i]
    if item.session == sid and item.closed and #out < RECENTLY_CLOSED then
      out[#out + 1] = item
    end
  end
  return out
end

-- What a session left open at the end of `date`.
function M.snapshot(store, sid, date)
  local out = {}
  for _, item in ipairs(store.items) do
    if item.session == sid and item.opened <= date and (not item.closed or item.closed > date) then
      out[#out + 1] = item
    end
  end
  return out
end

local function known(store, meta, kind, text)
  for _, item in ipairs(store.items) do
    if
      item.project == meta.project
      and item.kind == kind
      and (not item.closed or item.session == meta.session)
      and same_text(item.text, text)
    then
      return true
    end
  end
  return false
end

-- Applies one day's model result. `meta` = { session, title, project, date }.
-- Returns how many items it closed.
function M.apply(store, meta, result)
  local closed = 0
  local offered = {}
  for _, item in ipairs(M.open_for_project(store, meta.project)) do
    if item.opened <= meta.date then
      offered[item.id] = true
    end
  end
  for _, id in ipairs(result.resolved) do
    if offered[id] and M.close(store, id, meta.date, "model") then
      closed = closed + 1
    end
  end
  for _, new in ipairs(result.open) do
    local text = digest.one_line(new.text)
    if text ~= "" and not known(store, meta, new.kind, text) then
      store.items[#store.items + 1] = {
        id = "i" .. string.format("%d", store.next_id),
        kind = new.kind,
        project = meta.project,
        text = text,
        session = meta.session,
        title = meta.title,
        opened = meta.date,
      }
      store.next_id = store.next_id + 1
    end
  end
  return closed
end

return M
