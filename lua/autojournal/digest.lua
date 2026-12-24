local M = {}

local COMPACTION_PROMPT = "What did we do so far?"
local GAP = "[... trimmed ...]"
local MAX_COMMAND = 300

local EDIT_TOOLS = { write = true, edit = true, edit_lines = true, insert_lines = true, multiedit = true }

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function one_line(s)
  return trim((s:gsub("%s+", " ")))
end

M.one_line = one_line

-- Cuts at most `n` bytes from the front or back without splitting a UTF-8 character.
local function head(s, n)
  if #s <= n then
    return s
  end
  while n > 0 do
    local b = s:byte(n + 1)
    if b < 128 or b >= 192 then
      break
    end
    n = n - 1
  end
  return s:sub(1, n)
end

local function tail(s, n)
  if #s <= n then
    return s
  end
  local from = #s - n + 1
  while from <= #s do
    local b = s:byte(from)
    if b < 128 or b >= 192 then
      break
    end
    from = from + 1
  end
  return s:sub(from)
end

local function shorten(s, n)
  if #s <= n then
    return s
  end
  local half = math.max(0, (n - #GAP - 2) // 2)
  return head(s, half) .. "\n" .. GAP .. "\n" .. tail(s, half)
end

local function blocks(msg)
  return type(msg.content) == "table" and msg.content or {}
end

local function key(msg)
  local parts = { tostring(msg.role), tostring(msg.created_at) }
  for _, b in ipairs(blocks(msg)) do
    parts[#parts + 1] = tostring(b.type) .. ":" .. tostring(b.text or b.id or b.tool_use_id or b.thinking or "")
  end
  return table.concat(parts, "\0")
end

local function is_compaction_prompt(msg)
  local b = msg and msg.role == "user" and blocks(msg)[1]
  return b and b.type == "text" and b.text == COMPACTION_PROMPT
end

-- Joins transcript windows into one deduplicated list ordered by time. A window
-- that follows a compaction opens with a summary of turns other windows hold.
function M.merge(windows)
  local out, seen = {}, {}
  for _, messages in ipairs(windows) do
    local skip = #windows > 1 and is_compaction_prompt(messages[1]) and 2 or 0
    for i, msg in ipairs(messages) do
      if i > skip and type(msg.created_at) == "number" then
        local k = key(msg)
        if not seen[k] then
          seen[k] = true
          out[#out + 1] = { msg = msg, order = #out }
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a.msg.created_at ~= b.msg.created_at then
      return a.msg.created_at < b.msg.created_at
    end
    return a.order < b.order
  end)
  local list = {}
  for i, e in ipairs(out) do
    list[i] = e.msg
  end
  return list
end

function M.date_of(ms)
  return os.date("%Y-%m-%d", ms // 1000)
end

-- Whole days that hold at least one message newer than `after_ms`.
function M.days(messages, after_ms)
  local days, by_date = {}, {}
  for _, msg in ipairs(messages) do
    local date = M.date_of(msg.created_at)
    local day = by_date[date]
    if not day then
      day = { date = date, messages = {}, fresh = false }
      by_date[date] = day
      days[#days + 1] = day
    end
    day.messages[#day.messages + 1] = msg
    if msg.created_at > after_ms then
      day.fresh = true
    end
  end
  local out = {}
  for _, day in ipairs(days) do
    if day.fresh then
      out[#out + 1] = day
    end
  end
  return out
end

local function result_text(content)
  if type(content) == "string" then
    return content
  end
  local parts = {}
  if type(content) == "table" then
    for _, b in ipairs(content) do
      if type(b) == "table" and type(b.text) == "string" then
        parts[#parts + 1] = b.text
      end
    end
  end
  return table.concat(parts, "\n")
end

-- Tool names by call id, over the whole session so an answer given after
-- midnight still finds its question.
function M.index(messages)
  local names = {}
  for _, msg in ipairs(messages) do
    for _, b in ipairs(blocks(msg)) do
      if b.type == "tool_use" then
        names[b.id] = b.name
      end
    end
  end
  return names
end

local function collect_tool(state, name, input)
  if type(input) ~= "table" then
    return
  end
  if EDIT_TOOLS[name] and type(input.path) == "string" then
    if not state.edited[input.path] then
      state.edited[input.path] = true
      state.files[#state.files + 1] = input.path
    end
  elseif name == "bash" and type(input.command) == "string" then
    state.entries[#state.entries + 1] =
      { kind = "command", text = "$ " .. head(one_line(input.command), MAX_COMMAND) }
  elseif name == "todo_write" and type(input.todos) == "table" then
    state.todos = input.todos
  elseif name == "question" and type(input.questions) == "table" then
    for _, q in ipairs(input.questions) do
      if type(q) == "table" and type(q.question) == "string" then
        local label = type(q.header) == "string" and ("[" .. q.header .. "] ") or ""
        state.entries[#state.entries + 1] = { kind = "question", text = "QUESTION: " .. label .. one_line(q.question) }
      end
    end
  elseif name == "batch" and type(input.tool_calls) == "table" then
    for _, call in ipairs(input.tool_calls) do
      if type(call) == "table" then
        collect_tool(state, call.tool, type(call.parameters) == "table" and call.parameters or call)
      end
    end
  end
end

-- Keeps only the file edits of a subagent. Its talk and commands are noise next
-- to the main session, which already reports what the subagent did.
function M.subagent_edits(messages)
  local out = {}
  for _, msg in ipairs(messages) do
    local state = { entries = {}, files = {}, edited = {} }
    for _, b in ipairs(blocks(msg)) do
      if b.type == "tool_use" then
        collect_tool(state, b.name, b.input)
      end
    end
    if #state.files > 0 then
      local content = {}
      for i, file in ipairs(state.files) do
        content[i] = { type = "tool_use", id = "edit:" .. file, name = "write", input = { path = file } }
      end
      out[#out + 1] = { role = "assistant", created_at = msg.created_at, content = content }
    end
  end
  return out
end

local function size(entries)
  local n = 0
  for _, e in ipairs(entries) do
    if not e.dropped then
      n = n + #e.text + 2
    end
  end
  return n
end

local function drop_from_middle(entries, kind, limit)
  local candidates = {}
  local mid = (#entries + 1) / 2
  for i, e in ipairs(entries) do
    if e.kind == kind then
      candidates[#candidates + 1] = i
    end
  end
  table.sort(candidates, function(a, b)
    local da, db = math.abs(a - mid), math.abs(b - mid)
    if da ~= db then
      return da < db
    end
    return a < b
  end)
  local total = size(entries)
  for _, i in ipairs(candidates) do
    if total <= limit then
      return
    end
    entries[i].dropped = true
    total = total - #entries[i].text - 2
  end
end

local function join(entries)
  local out, gap = {}, false
  for _, e in ipairs(entries) do
    if e.dropped then
      if not gap then
        out[#out + 1] = GAP
      end
      gap = true
    else
      out[#out + 1] = e.text
      gap = false
    end
  end
  return table.concat(out, "\n\n")
end

-- Returns the text the model reads for one day, or nil when nothing was said.
function M.render(messages, names, limit)
  local state = { entries = {}, files = {}, edited = {} }
  local entries = state.entries
  local spoke = false

  for _, msg in ipairs(messages) do
    local said = {}
    local visible = msg.display_text ~= "" and msg.kind ~= "observation" and msg.kind ~= "context_update"
    for _, b in ipairs(blocks(msg)) do
      if b.type == "text" and visible and type(b.text) == "string" then
        said[#said + 1] = b.text
      end
    end
    local text = table.concat(said, "\n")
    if visible and msg.role == "user" and type(msg.display_text) == "string" then
      text = msg.display_text
    end
    text = trim(text)
    if text ~= "" then
      spoke = true
      local kind = msg.role == "user" and "user" or "assistant"
      entries[#entries + 1] = { kind = kind, text = kind:upper() .. ": " .. text }
    end
    for _, b in ipairs(blocks(msg)) do
      if b.type == "tool_use" then
        collect_tool(state, b.name, b.input)
      elseif b.type == "tool_result" and names[b.tool_use_id] == "question" then
        entries[#entries + 1] = { kind = "question", text = "ANSWER: " .. trim(result_text(b.content)) }
      end
    end
  end

  if not spoke and #entries == 0 and #state.files == 0 and not state.todos then
    return nil
  end

  local footer = {}
  if #state.files > 0 then
    footer[#footer + 1] = "FILES EDITED:\n" .. table.concat(state.files, "\n")
  end
  if state.todos then
    local lines = {}
    for _, t in ipairs(state.todos) do
      if type(t) == "table" and type(t.content) == "string" then
        lines[#lines + 1] = "- [" .. tostring(t.status) .. "] " .. one_line(t.content)
      end
    end
    if #lines > 0 then
      footer[#footer + 1] = "FINAL TODO LIST:\n" .. table.concat(lines, "\n")
    end
  end
  local foot = shorten(table.concat(footer, "\n\n"), limit // 4)

  local room = limit - #foot - 2
  -- Room for the gap markers that replace what is dropped.
  local target = room - 10 * (#GAP + 2)
  if size(entries) > room then
    drop_from_middle(entries, "assistant", target)
    drop_from_middle(entries, "command", target)
    if size(entries) > target then
      local kept = 0
      for _, e in ipairs(entries) do
        kept = kept + (e.dropped and 0 or 1)
      end
      for _, e in ipairs(entries) do
        e.text = shorten(e.text, math.max(200, target // kept))
      end
    end
  end
  local body = shorten(join(entries), room)
  return foot == "" and body or (body .. "\n\n" .. foot)
end

return M
