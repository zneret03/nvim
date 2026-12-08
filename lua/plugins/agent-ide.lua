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
    end,
  },
}
