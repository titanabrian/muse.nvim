-- muse.nvim/lua/muse/strategies/claude.lua
-- Claude Code strategy.
--
-- Uses `claude -p <prompt>` with `--output-format stream-json --verbose` for streaming,
-- parses line-delimited JSON events, surfaces incremental text via `on_chunk`, and
-- delivers the authoritative final result via `on_done`.
--
-- Protocol (Claude Code stream-json events we care about):
--   {"type":"system","subtype":"init",...}              -- once, ignored
--   {"type":"assistant","message":{"content":[{"type":"text","text":"…"}]}, ...}  -- may appear multiple times
--   {"type":"result","subtype":"success","result":"…", ...}                       -- once at end
--   {"type":"result","is_error":true,"result":"…"}                                -- on error
--
-- Assistant messages carry snapshots of the reply so far (not deltas), so we use
-- the latest one verbatim for on_chunk and rely on the final `result` for on_done.

local M = {}

-- Models shown in the prompt's cycle selector.
-- Label is purely for display; id is what gets passed to `--model`.
M.models = {
  { id = "sonnet", label = "Claude Sonnet" },
  { id = "opus",   label = "Claude Opus" },
  { id = "haiku",  label = "Claude Haiku" },
}

-- System prompt that reshapes Claude Code from "agent investigating a codebase"
-- into "pure code transformer that replies with raw code and nothing else".
-- Without this, `claude -p` often volunteers things like
-- "Let me check the current README first." before transforming.
local SYSTEM_PROMPT = table.concat({
  "You are a focused code transformer inside a text editor.",
  "The user provides FILE metadata, an INSTRUCTION, and a CODE BLOCK.",
  "Apply the instruction to the code block and output ONLY the resulting code.",
  "",
  "Hard rules:",
  "- Output code only. No prose, no preamble, no postamble, no explanations.",
  "- Do not wrap your output in markdown code fences.",
  "- Do not ask clarifying questions; make the most reasonable assumption.",
  "- Do not invoke any tools. Do not read, write, or browse any files.",
  "- Preserve the original indentation style, language, and formatting conventions.",
  "- When FILE metadata is provided, emit code in the language implied by the",
  "  filename extension / filetype (e.g. .ts → TypeScript, .py → Python, .rs → Rust).",
  "  If there is no existing code to infer from, the filetype is authoritative.",
  "- If the instruction asks for new code (no existing block), output only that new code.",
}, "\n")

-- Wrap the user's prompt, file metadata, and selected code into an unambiguous request.
local function build_prompt(user_prompt, context, file_meta)
  local parts = {}

  if file_meta and (file_meta.filename or file_meta.filetype) then
    local bits = {}
    if file_meta.filename then
      table.insert(bits, file_meta.filename)
    end
    if file_meta.filetype then
      table.insert(bits, "filetype=" .. file_meta.filetype)
    end
    table.insert(parts, "FILE: " .. table.concat(bits, " · "))
    table.insert(parts, "")
  end

  table.insert(parts, "INSTRUCTION:")
  table.insert(parts, user_prompt)
  table.insert(parts, "")

  if context and context ~= "" then
    table.insert(parts, "CODE BLOCK:")
    table.insert(parts, context)
  else
    table.insert(parts, "(No existing code — produce the requested code from scratch,")
    table.insert(parts, " using the language indicated by the FILE metadata above.)")
  end

  return table.concat(parts, "\n")
end

---@class MuseFileMeta
---@field filename string|nil              -- basename of the current buffer's file, if any
---@field filetype string|nil              -- nvim `filetype` (e.g. "typescript", "python")

---@class MuseStrategyOpts
---@field prompt string                    -- user prompt
---@field context string                   -- selected code (empty string if none)
---@field file_meta MuseFileMeta|nil       -- current buffer's filename/filetype for language hints
---@field model string|nil                 -- model id (from M.models); nil uses Claude default
---@field stream boolean                   -- request streaming output
---@field config table                     -- strategy-specific config (cmd, extra_args, …)
---@field on_chunk fun(text: string)       -- current cumulative text snapshot
---@field on_done fun(text: string)        -- authoritative final text
---@field on_error fun(msg: string)

-- Pull all text blocks out of an assistant message's content array.
local function extract_assistant_text(msg)
  if not msg or type(msg.content) ~= "table" then return nil end
  local parts = {}
  for _, block in ipairs(msg.content) do
    if block.type == "text" and type(block.text) == "string" then
      table.insert(parts, block.text)
    end
  end
  if #parts == 0 then return nil end
  return table.concat(parts, "")
end

---@param opts MuseStrategyOpts
function M.run(opts)
  local cfg = opts.config or {}
  local cmd = cfg.cmd or "claude"

  if vim.fn.executable(cmd) ~= 1 then
    opts.on_error(("claude CLI not found: %q. Install Claude Code or set claude.cmd."):format(cmd))
    return
  end

  local wrapped_prompt = build_prompt(opts.prompt, opts.context, opts.file_meta)

  local args = {
    cmd,
    "-p", wrapped_prompt,
    -- Shape behavior: pure transformer, no tools, single turn.
    "--append-system-prompt", SYSTEM_PROMPT,
    "--disallowed-tools", "Bash,Read,Write,Edit,Glob,Grep,WebFetch,WebSearch",
    "--max-turns", "1",
  }
  if opts.stream then
    -- stream-json requires --verbose to actually emit events (Claude Code quirk).
    table.insert(args, "--output-format")
    table.insert(args, "stream-json")
    table.insert(args, "--verbose")
  end
  if opts.model then
    table.insert(args, "--model")
    table.insert(args, opts.model)
  end
  for _, extra in ipairs(cfg.extra_args or {}) do
    table.insert(args, extra)
  end

  -- Stream state:
  local line_buffer = ""       -- partial tail waiting for a newline
  local latest_snapshot = ""   -- last assistant text seen
  local final_result = nil     -- set by the `result` event
  local stream_error = nil     -- set if any `result` reports is_error

  local function handle_line(line)
    if line == "" then return end
    local ok, parsed = pcall(vim.json.decode, line)
    if not ok or type(parsed) ~= "table" then
      -- Partial or non-JSON line; silently skip.
      return
    end
    if parsed.type == "assistant" then
      local text = extract_assistant_text(parsed.message)
      if text and text ~= "" then
        latest_snapshot = text
        vim.schedule(function() opts.on_chunk(text) end)
      end
    elseif parsed.type == "result" then
      if parsed.is_error then
        stream_error = parsed.result or "claude reported an error"
      else
        final_result = parsed.result or latest_snapshot
      end
    end
    -- Other types (system/init, etc.) ignored.
  end

  -- vim.system stdout handler runs in fast context; only do cheap buffer work here,
  -- schedule Neovim API calls back to the main loop via vim.schedule inside handle_line.
  local stdout_handler = nil
  if opts.stream then
    stdout_handler = function(err, data)
      if err or not data or data == "" then return end
      line_buffer = line_buffer .. data
      while true do
        local nl = line_buffer:find("\n", 1, true)
        if not nl then break end
        local line = line_buffer:sub(1, nl - 1)
        line_buffer = line_buffer:sub(nl + 1)
        handle_line(line)
      end
    end
  end

  -- Context is embedded into `wrapped_prompt` (INSTRUCTION: / CODE BLOCK: sections),
  -- so we don't send it again via stdin. Keeps the invocation single-shot and avoids
  -- Claude confusing the two sources.
  --
  -- cwd: run outside the user's project so Claude Code doesn't load per-project
  -- memory, skills, hooks, or session files. Those are meant for agentic sessions
  -- and can add multiple seconds + 16k+ cached tokens to a transform that doesn't
  -- need any of them. Override via config.cwd if you want project context back.
  vim.system(args, {
    cwd = cfg.cwd or "/tmp",
    text = true,
    stdout = stdout_handler,
  }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        opts.on_error(("claude exited %d: %s"):format(res.code, res.stderr or "<no stderr>"))
        return
      end

      if opts.stream then
        -- Flush any trailing non-newline-terminated line.
        if line_buffer ~= "" then
          handle_line(line_buffer)
          line_buffer = ""
        end
        if stream_error then
          opts.on_error(stream_error)
          return
        end
        if final_result then
          opts.on_done(final_result)
          return
        end
        if latest_snapshot ~= "" then
          opts.on_done(latest_snapshot)
          return
        end
        opts.on_error("claude stream ended without producing content")
      else
        local stdout = res.stdout or ""
        if stdout:match("^%s*$") then
          opts.on_error("claude returned empty output")
          return
        end
        opts.on_done(stdout)
      end
    end)
  end)
end

return M
