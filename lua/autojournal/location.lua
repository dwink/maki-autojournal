local M = {}

local EKPHOS_CONFIG = "~/.config/ekphos/config.toml"

function M.expand(path)
  return (path:gsub("^~", function()
    return maki.uv.os_homedir()
  end))
end

-- The `notes_dir` value under [general] in the text of an ekphos config.
function M.notes_dir(toml)
  local general = false
  for line in toml:gmatch("[^\r\n]+") do
    local section = line:match("^%s*%[([^%[%]]+)%]")
    if section then
      general = section:match("^%s*(.-)%s*$") == "general"
    elseif general then
      local quote, value = line:match("^%s*notes_dir%s*=%s*([\"'])(.-)%1")
      if quote then
        return value
      end
    end
  end
  return nil
end

-- The journal folder as the user would write it, or nil and an error.
function M.journal(opts)
  local root, source = opts.notes_root, "notes_root"
  if root == "ekphos" then
    local text, err = maki.fs.read(M.expand(EKPHOS_CONFIG))
    if not text then
      return nil, "cannot read " .. EKPHOS_CONFIG .. ": " .. tostring(err)
    end
    root, source = M.notes_dir(text), "notes_dir in " .. EKPHOS_CONFIG
    if not root then
      return nil, "no " .. source
    end
  end
  if not root:match("^/") and not root:match("^~/") then
    return nil, source .. " must start with / or ~/"
  end
  if not opts.folder:match("[^/%.%s]") then
    return nil, "folder must be a name"
  end
  return maki.fs.joinpath((root:gsub("/+$", "")), opts.folder)
end

return M
