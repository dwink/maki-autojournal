local M = {}

local SECTIONS = { { "incomplete", "Incomplete work" }, { "decision", "Open decisions" } }

function M.kebab(s)
  return (s:lower():gsub("[^%w\128-\255]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end

local function begin_marker(sid)
  return "<!-- aj:begin " .. sid .. " -->"
end

local function end_marker(sid)
  return "<!-- aj:end " .. sid .. " -->"
end

local function bullets(out, heading, list)
  if #list == 0 then
    return
  end
  out[#out + 1] = ""
  out[#out + 1] = "**" .. heading .. "**"
  out[#out + 1] = ""
  for _, text in ipairs(list) do
    out[#out + 1] = "- " .. text
  end
end

-- `entry` = { session, project, title, tags, summary, done, decisions, left_open }
function M.block(entry)
  local tags = {}
  for i, tag in ipairs(entry.tags) do
    tags[i] = "#" .. tag
  end
  local out = {
    begin_marker(entry.session),
    "## " .. entry.project .. ": " .. entry.title,
    "",
    "Tags: " .. table.concat(tags, " "),
    "",
    entry.summary,
  }
  bullets(out, "Done", entry.done)
  bullets(out, "Decisions", entry.decisions)
  bullets(out, "Left open", entry.left_open)
  out[#out + 1] = end_marker(entry.session)
  return table.concat(out, "\n")
end

local function split_frontmatter(text)
  if text:sub(1, 4) ~= "---\n" then
    return {}, text
  end
  local from, to = text:find("\n---\n", 4, true)
  if not from then
    return {}, text
  end
  local lines = {}
  for line in (text:sub(5, from)):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  return lines, text:sub(to + 1)
end

-- Tags from the `Tags:` line of every session block in a day file.
function M.tags(text)
  local out, seen = {}, {}
  local inside, found = false, false
  for line in text:gmatch("[^\n]+") do
    if line:match("^<!%-%- aj:begin ") then
      inside, found = true, false
    elseif line:match("^<!%-%- aj:end ") then
      inside = false
    elseif inside and not found and line:match("^Tags: ") then
      found = true
      for tag in line:gmatch("#(%S+)") do
        if not seen[tag] then
          seen[tag] = true
          out[#out + 1] = tag
        end
      end
    end
  end
  return out
end

local function replace_block(body, sid, block)
  local from, begin_to = body:find(begin_marker(sid), 1, true)
  if not from then
    local sep = ""
    if body ~= "" then
      sep = body:sub(-2) == "\n\n" and "" or body:sub(-1) == "\n" and "\n" or "\n\n"
    end
    return body .. sep .. block .. "\n"
  end
  local _, to = body:find(end_marker(sid), begin_to, true)
  local next_begin = body:find("<!-- aj:begin ", begin_to, true)
  -- Without its own end marker the extent is unknown, so keep the text after it.
  if not to or (next_begin and next_begin < to) then
    to = begin_to
  end
  return body:sub(1, from - 1) .. block .. body:sub(to + 1)
end

-- Replaces or appends one session's block and refreshes `date` and `tags`.
-- A file whose first line ends in CRLF is written back with CRLF throughout.
function M.upsert(existing, date, sid, block)
  existing = existing or ""
  local crlf = existing:match("^[^\n]*\r\n") ~= nil
  if crlf then
    existing = existing:gsub("\r\n", "\n")
  end
  local front, body = split_frontmatter(existing)
  body = replace_block(body, sid, block)

  local lines = { "---", "date: " .. date, "tags: [" .. table.concat(M.tags(body), ", ") .. "]" }
  local in_tags = false
  for _, line in ipairs(front) do
    if line:match("^tags:") then
      in_tags = true
    elseif in_tags and line:match("^%s*%- ") then
      in_tags = true
    else
      in_tags = false
      if not line:match("^date:") then
        lines[#lines + 1] = line
      end
    end
  end
  lines[#lines + 1] = "---"
  local text = table.concat(lines, "\n") .. "\n" .. body
  return crlf and (text:gsub("\n", "\r\n")) or text
end

-- Rewrites the "Left open" list of one session's block and nothing else.
-- Text without a complete block for the session is returned as it is.
function M.set_left_open(text, sid, list)
  local crlf = text:match("^[^\n]*\r\n") ~= nil
  local body = crlf and text:gsub("\r\n", "\n") or text
  local _, begin_to = body:find(begin_marker(sid), 1, true)
  local stop = begin_to and body:find("\n" .. end_marker(sid), begin_to, true)
  local next_begin = begin_to and body:find("<!-- aj:begin ", begin_to, true)
  if not stop or (next_begin and next_begin < stop) then
    return text
  end
  local section = body:find("\n\n**Left open**\n", begin_to, true)
  local keep = section and section < stop and section or stop
  local lines = {}
  bullets(lines, "Left open", list)
  local new = #lines > 0 and "\n" .. table.concat(lines, "\n") or ""
  local out = body:sub(1, keep - 1) .. new .. body:sub(stop)
  return crlf and (out:gsub("\n", "\r\n")) or out
end

function M.open_md(store)
  local projects, by_project, count = {}, {}, 0
  for _, item in ipairs(store.items) do
    if not item.closed then
      count = count + 1
      if not by_project[item.project] then
        by_project[item.project] = {}
        projects[#projects + 1] = item.project
      end
      table.insert(by_project[item.project], item)
    end
  end
  table.sort(projects)

  local out = {
    "# Open items",
    "",
    "Generated by maki-autojournal. Tick a box to close an item on the next `/journal`.",
    "Any other edit to this file is lost.",
  }
  if count == 0 then
    out[#out + 1] = ""
    out[#out + 1] = "Nothing open."
  end
  for _, project in ipairs(projects) do
    out[#out + 1] = ""
    out[#out + 1] = "## " .. project
    for _, section in ipairs(SECTIONS) do
      local lines = {}
      for _, item in ipairs(by_project[project]) do
        if item.kind == section[1] then
          -- ekphos lists a checkbox as a task only with this tag on the line.
          lines[#lines + 1] = "- [ ] #task "
            .. item.text
            .. " (since "
            .. item.opened
            .. ", "
            .. item.title
            .. ") <!-- aj:item "
            .. item.id
            .. " -->"
        end
      end
      if #lines > 0 then
        out[#out + 1] = ""
        out[#out + 1] = "### " .. section[2]
        out[#out + 1] = ""
        out[#out + 1] = table.concat(lines, "\n")
      end
    end
  end
  return table.concat(out, "\n") .. "\n", count
end

return M
