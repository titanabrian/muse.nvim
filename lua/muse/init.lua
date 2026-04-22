-- muse.nvim
-- Select code (visual or current line) -> type a prompt in a floating window
-- -> prompt + selection piped through `claude -p` -> result replaces the range.
--
-- Minimum requirements:
--   - Neovim 0.10+ (uses vim.system)
--   - `claude` CLI on $PATH

local M = {}

---@class MuseOptions
---@field claude_cmd string   Command to invoke Claude Code (default: "claude")
---@field model string|nil    Model override passed as --model (default: nil → Claude default)
---@field extra_args string[] Extra args appended to the claude invocation
M.opts = {
  claude_cmd = "claude",
  model = nil,
  extra_args = {},
}

---@param opts MuseOptions|nil
function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

-- ─────────────────────────────────────────────────────────────
-- Helpers
-- ─────────────────────────────────────────────────────────────

-- Strip leading/trailing markdown code fences like ```lua ... ``` from claude output.
-- Claude likes to wrap code blocks; we want the raw code.
local function strip_code_fences(text)
  -- Normalize line endings
  text = text:gsub("\r\n", "\n")

  local lines = vim.split(text, "\n", { plain = true })

  -- Remove leading blank lines
  while #lines > 0 and lines[1]:match("^%s*$") do
    table.remove(lines, 1)
  end
  -- Remove trailing blank lines
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    table.remove(lines)
  end

  -- If first line starts with ``` (possibly with a language) and last is ```, strip both.
  if #lines >= 2 and lines[1]:match("^```") and lines[#lines]:match("^```%s*$") then
    table.remove(lines, 1)
    table.remove(lines)
  end

  return lines
end

-- Build the array of args passed to the claude CLI.
local function build_claude_args(prompt)
  local args = { "-p", prompt }
  if M.opts.model then
    table.insert(args, "--model")
    table.insert(args, M.opts.model)
  end
  for _, a in ipairs(M.opts.extra_args) do
    table.insert(args, a)
  end
  return args
end

-- ─────────────────────────────────────────────────────────────
-- Prompt UI
-- ─────────────────────────────────────────────────────────────

-- Open a floating prompt buffer. `on_submit(prompt)` is called with the typed text
-- when the user presses <CR> in normal mode. The window is closed either way.
local function open_prompt(on_submit, on_cancel)
  local buf = vim.api.nvim_create_buf(false, true) -- unlisted, scratch
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"

  local width = math.min(80, math.floor(vim.o.columns * 0.8))
  local height = 8
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " Muse ",
    title_pos = "center",
  })

  -- Start in insert mode so the user can just type.
  vim.cmd.startinsert()

  local closed = false
  local function close()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  local function submit()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local prompt = table.concat(lines, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
    close()
    if prompt == "" then
      vim.notify("muse: empty prompt, aborting", vim.log.levels.WARN)
      if on_cancel then on_cancel() end
      return
    end
    on_submit(prompt)
  end

  local function cancel()
    close()
    if on_cancel then on_cancel() end
  end

  -- <CR> in normal mode submits; <Esc>/q cancels.
  vim.keymap.set("n", "<CR>", submit, { buffer = buf, nowait = true })
  vim.keymap.set("i", "<C-s>", submit, { buffer = buf, nowait = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, nowait = true })
  vim.keymap.set("n", "q", cancel, { buffer = buf, nowait = true })
end

-- ─────────────────────────────────────────────────────────────
-- Claude invocation
-- ─────────────────────────────────────────────────────────────

-- Run `claude -p <prompt>` with `context` on stdin, call `on_done(lines)` on success
-- or `on_error(msg)` on failure. Fully async.
local function run_claude(prompt, context, on_done, on_error)
  if vim.fn.executable(M.opts.claude_cmd) ~= 1 then
    on_error(("claude CLI not found at %q. Set vim.g.muse_claude_cmd or install Claude Code."):format(M.opts.claude_cmd))
    return
  end

  local args = { M.opts.claude_cmd }
  vim.list_extend(args, build_claude_args(prompt))

  vim.system(args, {
    stdin = context,
    text = true,
  }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        on_error(("claude exited %d: %s"):format(res.code, res.stderr or res.stdout or "<no output>"))
        return
      end
      local stdout = res.stdout or ""
      if stdout:match("^%s*$") then
        on_error("claude returned empty output")
        return
      end
      on_done(strip_code_fences(stdout))
    end)
  end)
end

-- ─────────────────────────────────────────────────────────────
-- Entry point
-- ─────────────────────────────────────────────────────────────

---@param args { line1: integer, line2: integer, has_range: boolean }
function M.run(args)
  local bufnr = vim.api.nvim_get_current_buf()

  -- Translate 1-indexed line numbers from the user command into 0-indexed row range
  -- for nvim_buf_{get,set}_lines.
  local start_row = args.line1 - 1
  local end_row = args.line2 -- exclusive in nvim_buf_set_lines, matches

  local context_lines = vim.api.nvim_buf_get_lines(bufnr, start_row, end_row, false)
  local context = table.concat(context_lines, "\n")

  -- Virtual-text indicator while claude is thinking.
  local ns = vim.api.nvim_create_namespace("muse")
  local mark_id
  local function show_indicator()
    mark_id = vim.api.nvim_buf_set_extmark(bufnr, ns, start_row, 0, {
      virt_text = { { "  muse: thinking…", "Comment" } },
      virt_text_pos = "eol",
    })
  end
  local function clear_indicator()
    if mark_id then
      pcall(vim.api.nvim_buf_del_extmark, bufnr, ns, mark_id)
      mark_id = nil
    end
  end

  open_prompt(function(prompt)
    show_indicator()
    run_claude(
      prompt,
      context,
      function(lines)
        clear_indicator()
        -- Guard: buffer may have been deleted between request and response.
        if not vim.api.nvim_buf_is_valid(bufnr) then
          vim.notify("muse: buffer no longer valid, skipping inject", vim.log.levels.WARN)
          return
        end
        vim.api.nvim_buf_set_lines(bufnr, start_row, end_row, false, lines)
      end,
      function(err)
        clear_indicator()
        vim.notify("muse: " .. err, vim.log.levels.ERROR)
      end
    )
  end, function()
    clear_indicator()
  end)
end

return M
