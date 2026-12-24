local run = require("autojournal.run")
local tracker = require("autojournal.tracker")

local opts = maki.api.register_options({
  notes_root = { default = "~/Documents/ekphos", desc = 'Notes folder, or "ekphos" for notes_dir from the ekphos config.' },
  folder = { default = "autojournal", desc = "Folder in notes_root that holds the journal." },
  model = { default = "compaction", desc = 'Model that writes entries: "compaction", "session" or a model spec.' },
  max_digest_chars = { default = 60000, min = 4000, desc = "Most transcript bytes sent to the model per session and day." },
})

local running = false

maki.api.create_autocmd({ "TurnStart", "TurnEnd" }, {
  callback = function(ev)
    if ev.data.reason ~= "dropped" then
      tracker.touch(ev.data.session_id)
    end
  end,
})

-- A run cut off by a reload or exit cannot release its own lock.
maki.api.create_autocmd("SessionEnd", {
  callback = function(ev)
    local reason = ev.data.reason
    if running and (reason == "reload" or reason == "shutdown") then
      tracker.unlock()
    end
  end,
})

local function status()
  maki.async.spawn(function()
    local ok, result = pcall(run.status, opts)
    if not ok then
      maki.log.error("autojournal: " .. tostring(result))
    end
    maki.ui.chat_item({
      id = "status-" .. string.format("%d", tracker.now_ms()),
      session = assert(maki.session.current()),
      label = "journal",
      title = "Status",
      status = ok and "done" or "failed",
      detail = tostring(result),
    })
  end)
end

maki.api.register_command({
  name = "/journal",
  description = "Summarise new session activity into the journal, or show its status with `status`",
  nargs = "*",
  handler = function(cmd)
    if #cmd.fargs == 1 and cmd.fargs[1] == "status" then
      status()
      return
    end
    if #cmd.fargs > 0 then
      maki.notify("usage: /journal [status]", "warn", { title = "journal" })
      return
    end
    if running then
      maki.notify("a run is already in progress", "warn", { title = "journal" })
      return
    end
    running = true
    maki.async.spawn(function()
      local ok, err = pcall(function()
        local owner = assert(maki.session.current())
        local item = { id = "run-" .. string.format("%d", tracker.now_ms()), session = owner, label = "journal" }
        local function show(status, title, detail)
          item.status, item.title, item.detail = status, title, detail
          maki.ui.chat_item(item)
        end
        show("running", "Reading sessions")
        local success, result = run.start(opts, owner, function(text)
          show("running", text)
        end)
        show(success and "done" or "failed", "Journal", result)
        if not run.is_live(owner) then
          maki.notify(result, success and "info" or "warn", { title = "journal" })
        end
      end)
      running = false
      if not ok then
        maki.log.error("autojournal: " .. tostring(err))
        maki.notify(tostring(err), "error", { title = "journal" })
      end
    end)
  end,
})
