-- Agent-IDE: run and review Claude Code sessions from Neovim
-- https://github.com/ssp-data/agent-ide.nvim

-- WSL has none of the players the plugin looks for (pw-play, paplay, aplay, afplay):
-- play the chime through Windows instead. The plugin appends the WAV path, which is $1 here.
local wsl_chime = {
  "sh",
  "-c",
  [[exec powershell.exe -NoProfile -NonInteractive -Command "(New-Object Media.SoundPlayer '$(wslpath -w "$1")').PlaySync()"]],
  "agent-ide-chime",
}

-- Claude Code records agent-ide (fd77687) does not know: each would show as an `unknown` fold.
-- `:AgentsUnknownTypes` lists the ones still slipping through; add their names here.
local extra_bookkeeping = { "session-owner", "api-request-route", "tools-used", "bridge-session" }

-- Wraps the parser from outside the plugin so `:Lazy update` keeps it; every caller looks
-- `parse_record` up on the module table, so one wrapper covers chats, search and the index.
local function hide_bookkeeping()
  local parse = require("agent-ide.transcript.parse")
  if parse._local_bookkeeping then
    return
  end
  local skip = {}
  for _, t in ipairs(extra_bookkeeping) do
    skip[t] = true
  end
  parse._local_bookkeeping = skip
  local parse_record = parse.parse_record
  parse.parse_record = function(line)
    local events, invalid = parse_record(line)
    local ev = #events == 1 and events[1] or nil
    if ev and ev.kind == "unknown" and skip[ev.label] then
      return {}, false
    end
    return events, invalid
  end
end

local function list_unknown_types(cmd)
  local parse = require("agent-ide.transcript.parse")
  local files = vim.fn.glob(vim.fn.expand("~/.claude/projects") .. "/*/*.jsonl", false, true)
  table.sort(files, function(a, b)
    return vim.fn.getftime(a) > vim.fn.getftime(b)
  end)
  local limit, counts = tonumber(cmd.args) or 20, {}
  for i = 1, math.min(limit, #files) do
    for line in io.lines(files[i]) do
      for _, ev in ipairs((parse.parse_record(line))) do
        if ev.kind == "unknown" then
          counts[ev.label] = (counts[ev.label] or 0) + 1
        end
      end
    end
  end
  local out = {}
  for label, n in pairs(counts) do
    out[#out + 1] = ("%6d  %s"):format(n, label)
  end
  table.sort(out, function(a, b)
    return a > b
  end)
  local head = ("unknown record types in the newest %d transcripts"):format(math.min(limit, #files))
  vim.notify(head .. ":\n" .. (#out > 0 and table.concat(out, "\n") or "  none"))
end

-- Effort of the chat last shown in the Agents tab, for the footer. agent-ide does not track
-- effort: Claude Code stamps it on every assistant record, and `/effort` leaves a local_command.
local effort = { session = nil, cache = {} }
local EFFORT_TAIL = 256 * 1024

local function effort_of_record(line)
  if not line:find('effort', 1, true) then
    return nil
  end
  local ok, r = pcall(vim.json.decode, line)
  if not ok or type(r) ~= "table" then
    return nil
  end
  if r.type == "assistant" and not r.isSidechain and type(r.effort) == "string" then
    return r.effort
  end
  local run = r.type == "system" and r.subtype == "local_command" and r.commandRun
  if type(run) == "table" and run.command == "effort" and type(run.args) == "string" and run.args ~= "" then
    return run.args
  end
end

local function effort_from_transcript(path)
  local st = path and vim.uv.fs_stat(path)
  if not st then
    return nil
  end
  local c = effort.cache[path]
  if c and c.size == st.size then
    return c.value
  end
  local value = c and c.value
  local f = io.open(path, "rb")
  if f then
    f:seek("set", math.max(0, st.size - EFFORT_TAIL))
    local lines = vim.split(f:read("*a") or "", "\n", { plain = true })
    f:close()
    -- the first line of a cut tail is partial; a record past the tail keeps the cached value
    for i = #lines, (st.size > EFFORT_TAIL and 2 or 1), -1 do
      local v = effort_of_record(lines[i])
      if v then
        value = v
        break
      end
    end
  end
  effort.cache[path] = { size = st.size, value = value }
  return value
end

-- New sessions: `--effort` in claude.cmd, else ~/.claude/settings.json.
local function default_effort()
  local cmd = require("agent-ide.config").get().claude.cmd or {}
  for i, a in ipairs(cmd) do
    if a == "--effort" and cmd[i + 1] then
      return cmd[i + 1]
    end
  end
  local ok, s = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(vim.fn.expand("~/.claude/settings.json")), "\n"))
  end)
  if not ok or type(s) ~= "table" then
    return nil
  end
  if type(s.effortLevel) == "string" then
    return s.effortLevel
  end
  local found
  for _, m in pairs(type(s.modelSettings) == "table" and s.modelSettings or {}) do
    if type(m) == "table" and type(m.effortLevel) == "string" then
      if found and found ~= m.effortLevel then
        return nil
      end
      found = m.effortLevel
    end
  end
  return found
end

local function effort_text()
  local current = require("agent-ide.ui.chat").current()
  if current then
    effort.session = current
  end
  local s = effort.session
  if not s then
    return ""
  end
  local v = effort_from_transcript(s.path)
  if v then
    return "effort " .. v
  end
  local d = default_effort()
  return d and ("effort " .. d .. " (default)") or ""
end

return {
  {
    "ssp-data/agent-ide.nvim",
    config = function(_, opts)
      require("agent-ide").setup(opts)
      hide_bookkeeping()
      vim.api.nvim_create_user_command("AgentsUnknownTypes", list_unknown_types, {
        nargs = "?",
        desc = "Agent-IDE: count the record types the transcript parser shows as unknown",
      })
    end,
    -- No `build = "make helper"`: it needs cargo, and without it the plugin uses its Lua backend.
    cmd = {
      "Agents",
      "AgentsSearch",
      "AgentsGraph",
      "AgentsDiff",
      "AgentsReview",
      "AgentsCloseIdle",
      "AgentsTrash",
      "AgentsChime",
      "AgentsUnknownTypes",
    },
    -- Load triggers only: setup() maps these keys itself and lazy.nvim replays the press.
    keys = {
      { "<leader>ai", desc = "Agent-IDE: toggle Agents tab" },
      { "<leader>an", desc = "Agent-IDE: next session that needs you" },
      { "<leader>a;", desc = "Agent-IDE: back to the last session" },
      { "<leader>as", desc = "Agent-IDE: search all sessions" },
      { "<leader>aP", desc = "Agent-IDE: prompt history" },
      { "<leader>ar", desc = "Agent-IDE: jump between review and its session" },
    },
    opts = {
      -- <leader>aa stays CopilotChat's (LazyVim ai.copilot-chat extra).
      keys = { toggle = "<leader>ai" },
      sound = vim.fn.has("wsl") == 1 and { cmd = wsl_chime } or nil,
      -- `claude -p` is an sdk-cli entrypoint, which caveman's SessionStart hook starts as manual (off);
      -- the env var opts these sessions back in.
      claude = { cmd = { "env", "CAVEMAN_DEFAULT_MODE=caveman", "claude" } },
    },
  },

  -- Renders the chat transcripts; other markdown files are left as they were.
  {
    "MeanderingProgrammer/render-markdown.nvim",
    ft = "markdown",
    -- Agent-IDE writes a reply while the prompt window has focus, and render-markdown re-renders only
    -- on events in the transcript's own window: a reply that did not scroll it stayed raw markdown.
    init = function()
      vim.api.nvim_create_autocmd("FileType", {
        group = vim.api.nvim_create_augroup("agent-ide-render-markdown", { clear = true }),
        pattern = "markdown",
        callback = function(ev)
          local buf = ev.buf
          if
            vim.bo[buf].buftype ~= "nofile"
            or vim.b[buf].agent_ide_rerender
            or not vim.api.nvim_buf_get_name(buf):match("^agents://")
          then
            return
          end
          vim.b[buf].agent_ide_rerender = true
          local timer, due = assert(vim.uv.new_timer()), false
          vim.api.nvim_buf_attach(buf, false, {
            on_lines = function()
              if due then
                return
              end
              due = true
              -- at most one render per 100 ms while a reply streams
              timer:start(
                100,
                0,
                vim.schedule_wrap(function()
                  due = false
                  if vim.api.nvim_buf_is_valid(buf) and package.loaded["render-markdown"] then
                    require("render-markdown").render({ buf = buf, event = "AgentIdeWrite" })
                  end
                end)
              )
            end,
            on_detach = function()
              timer:close()
            end,
          })
        end,
      })
    end,
    opts = {
      ignore = function(buf)
        return not vim.api.nvim_buf_get_name(buf):match("^agents://")
      end,
      -- the default ● is Agent-IDE's mark for the start of a Claude reply
      bullet = { icons = { "•", "◦", "▪", "▫" } },
    },
  },

  -- Footer: state of all sessions and the Claude quota, once Agent-IDE has loaded.
  {
    "nvim-lualine/lualine.nvim",
    optional = true,
    opts = function(_, opts)
      table.insert(opts.sections.lualine_x, 1, {
        function()
          return require("agent-ide").statusline()
        end,
        cond = function()
          return package.loaded["agent-ide"] ~= nil
        end,
        -- lualine calls this once at startup without checking cond: an unguarded
        -- require would load the plugin in every Neovim.
        color = function()
          if not package.loaded["agent-ide"] then
            return nil
          end
          local hl = vim.api.nvim_get_hl(0, { name = require("agent-ide").statusline_hl(), link = false })
          return hl.fg and { fg = ("#%06x"):format(hl.fg) } or nil
        end,
      })
      -- right of the quota windows: the effort of the chat last shown in the Agents tab
      table.insert(opts.sections.lualine_x, 2, {
        function()
          local ok, text = pcall(effort_text)
          return ok and text or ""
        end,
        cond = function()
          return package.loaded["agent-ide"] ~= nil
        end,
        color = function()
          if not package.loaded["agent-ide"] then
            return nil
          end
          local ok, text = pcall(effort_text)
          local hot = ok and (text:find("max", 1, true) or text:find("xhigh", 1, true))
          local hl = vim.api.nvim_get_hl(0, { name = hot and "DiagnosticWarn" or "Comment", link = false })
          return hl.fg and { fg = ("#%06x"):format(hl.fg) } or nil
        end,
      })
    end,
  },
}
