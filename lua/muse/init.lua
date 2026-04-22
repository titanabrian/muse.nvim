-- muse.nvim
-- Select code (visual or current line) -> type a prompt in a floating window
-- -> prompt + selection piped through a pluggable strategy (default: Claude Code)
-- -> result streams back into the buffer, replacing the selection.
--
-- Requirements:
--   - Neovim 0.10+ (uses vim.system with streaming stdout)
--   - The strategy's CLI on $PATH (default: `claude`)

local M = {}

---@class MuseOptions
---@field strategy string              Strategy module name under `muse.strategies.*` (default: "claude")
---@field default_model string|nil     Default model id to preselect in the prompt
---@field stream boolean               Stream output into the buffer as it arrives (default: true)
---@field animate_cps integer          Typewriter animation speed (chars/sec). 0 = instant.
---@field include_file_context boolean Send the whole file as context with the selection marked (default: true)
---@field max_file_lines integer       Cap for include_file_context; over this, only a window around the selection is sent
---@field context_window_lines integer Lines of context before/after the selection when the file is too big
---@field claude table                 Claude strategy config (cmd, extra_args, cwd)
M.opts = {
  strategy = "claude",
  default_model = "sonnet",
  stream = true,
  -- `claude -p` returns the complete response in a single event, so real token
  -- streaming isn't possible. This fakes the typewriter feel by revealing the
  -- response progressively. Set to 0 to disable and replace in one shot.
  animate_cps = 800,
  -- Include the full buffer around the selection so the model can see imports,
  -- existing helpers, and codebase style. Falls back to a window when the file
  -- is too big to avoid blowing the context window / cost.
  include_file_context = true,
  max_file_lines = 2000,
  context_window_lines = 200,
  claude = {
    cmd = "claude",
    cwd = nil,         -- default in strategy: /tmp (avoids project memory overhead)
    extra_args = {},
  },
}

---@param opts MuseOptions|nil
function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
end

-- ─────────────────────────────────────────────────────────────
-- Helpers
-- ─────────────────────────────────────────────────────────────

-- Strip leading/trailing markdown code fences and any stray <<<SELECTION_*>>>
-- markers from model output. The model is told not to emit those markers, but
-- we defend against slip-ups.
local function strip_code_fences(text)
  text = (text or ""):gsub("\r\n", "\n")
  local lines = vim.split(text, "\n", { plain = true })

  -- Drop any line that is just a selection marker, anywhere in the output.
  local cleaned = {}
  for _, line in ipairs(lines) do
    if not line:match("^%s*<<<SELECTION_START>>>%s*$")
      and not line:match("^%s*<<<SELECTION_END>>>%s*$") then
      table.insert(cleaned, line)
    end
  end
  lines = cleaned

  while #lines > 0 and lines[1]:match("^%s*$") do
    table.remove(lines, 1)
  end
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    table.remove(lines)
  end

  -- Opening fence (```lang or ```) -> drop first line.
  if #lines > 0 and lines[1]:match("^```") then
    table.remove(lines, 1)
  end
  -- Closing fence -> drop last line.
  if #lines > 0 and lines[#lines]:match("^```%s*$") then
    table.remove(lines)
  end

  return lines
end

-- ─────────────────────────────────────────────────────────────
-- Entry point
-- ─────────────────────────────────────────────────────────────

---@param args { line1: integer, line2: integer, has_range: boolean }
function M.run(args)
  local bufnr = vim.api.nvim_get_current_buf()

  -- 1-indexed inclusive line range from the command -> 0-indexed exclusive row range for the API.
  local start_row = args.line1 - 1
  local end_row = args.line2

  local context_lines = vim.api.nvim_buf_get_lines(bufnr, start_row, end_row, false)
  local context = table.concat(context_lines, "\n")

  -- Buffer metadata so the strategy can tell the model "this is a .ts file,
  -- generate TypeScript" without relying on syntax cues alone.
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local file_meta = {
    filename = filepath ~= "" and vim.fn.fnamemodify(filepath, ":t") or nil,
    filetype = vim.bo[bufnr].filetype ~= "" and vim.bo[bufnr].filetype or nil,
  }

  -- Whole-file context: send the buffer around the selection so the model sees
  -- imports, nearby helpers, and codebase style. The `selection_start`/
  -- `selection_end` indices point at the range to edit *within the returned
  -- lines slice* (1-indexed), so the strategy can wrap it in markers.
  local buffer_context = nil
  if M.opts.include_file_context then
    local total_lines = vim.api.nvim_buf_line_count(bufnr)
    if total_lines <= M.opts.max_file_lines then
      -- File fits under the cap: send the whole thing.
      buffer_context = {
        lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
        selection_start = args.line1,
        selection_end = args.line2,
        window_start = 1,
        total_lines = total_lines,
        truncated = false,
      }
    else
      -- Too big: send N lines of context before/after the selection only.
      local window = M.opts.context_window_lines
      local win_start = math.max(1, args.line1 - window)
      local win_end = math.min(total_lines, args.line2 + window)
      buffer_context = {
        lines = vim.api.nvim_buf_get_lines(bufnr, win_start - 1, win_end, false),
        -- Translate selection lines into indices within the window slice.
        selection_start = args.line1 - win_start + 1,
        selection_end = args.line2 - win_start + 1,
        window_start = win_start,
        total_lines = total_lines,
        truncated = true,
      }
    end
  end

  -- Load strategy dynamically so users can add their own without patching muse.
  local ok, strategy = pcall(require, "muse.strategies." .. M.opts.strategy)
  if not ok then
    vim.notify(
      ("muse: strategy %q not found (expected lua/muse/strategies/%s.lua)"):format(
        M.opts.strategy,
        M.opts.strategy
      ),
      vim.log.levels.ERROR
    )
    return
  end

  local strategy_config = M.opts[M.opts.strategy] or {}

  -- Progress indicator: virtual text at the first line of the range.
  local ns = vim.api.nvim_create_namespace("muse")
  local mark_id

  local function clear_indicator()
    if mark_id then
      pcall(vim.api.nvim_buf_del_extmark, bufnr, ns, mark_id)
      mark_id = nil
    end
  end

  local function show_indicator(text, hl)
    clear_indicator()
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    mark_id = vim.api.nvim_buf_set_extmark(bufnr, ns, start_row, 0, {
      virt_text = { { "  " .. text, hl or "Comment" } },
      virt_text_pos = "eol",
    })
  end

  -- As output arrives we replace the original range with the accumulated text.
  -- After the first replace, `current_end_row` tracks how far the new content extends
  -- so the next replace overwrites the full block (not the original selection).
  local current_end_row = end_row

  local function write_to_buffer(text)
    if not vim.api.nvim_buf_is_valid(bufnr) then return end
    local lines = strip_code_fences(text)
    if #lines == 0 then lines = { "" } end
    local ok_write, err = pcall(vim.api.nvim_buf_set_lines, bufnr, start_row, current_end_row, false, lines)
    if not ok_write then
      vim.notify("muse: buffer write failed: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    current_end_row = start_row + #lines
  end

  -- Typewriter animation: reveal `text` progressively at `chars_per_sec`.
  -- Calls `on_complete()` once the full text has been written. Each tick reveals a
  -- chunk of chars proportional to cps so total time ≈ #text / cps seconds.
  --
  -- Undo note: every tick calls nvim_buf_set_lines which by default creates a
  -- new undo entry. We use `undojoin` to merge each subsequent tick into the
  -- previous one, so the whole animation is a single `u` step for the user.
  local function write_animated(text, chars_per_sec, on_complete)
    if chars_per_sec <= 0 or #text == 0 then
      write_to_buffer(text)
      if on_complete then on_complete() end
      return
    end

    local tick_ms = 20 -- 50 updates/sec upper bound
    local chars_per_tick = math.max(1, math.ceil(chars_per_sec * tick_ms / 1000))
    local pos = 0
    local total = #text
    local first_tick = true

    local function tick()
      pos = math.min(total, pos + chars_per_tick)
      if first_tick then
        first_tick = false
      else
        -- Merge this edit into the previous tick's undo entry. `silent!` because
        -- undojoin errors if the buffer was modified outside our loop (user edit
        -- during animation); swallowing that just means the user gets one extra
        -- undo step, not a broken state.
        pcall(vim.cmd, "silent! undojoin")
      end
      write_to_buffer(text:sub(1, pos))
      if pos < total then
        vim.defer_fn(tick, tick_ms)
      elseif on_complete then
        on_complete()
      end
    end
    tick()
  end

  require("muse.prompt").open({
    models = strategy.models,
    initial_model = M.opts.default_model,
    on_submit = function(prompt, model_id)
      show_indicator("muse: contacting " .. model_id .. "…")

      strategy.run({
        prompt = prompt,
        context = context,
        file_meta = file_meta,
        buffer_context = buffer_context,
        model = model_id,
        stream = M.opts.stream,
        config = strategy_config,
        on_chunk = function(text)
          -- In practice `claude -p` fires on_chunk once with the full response
          -- rather than true token-by-token deltas, so we don't write mid-stream
          -- here — write_animated() handles the visible effect in on_done.
          show_indicator(("muse: receiving %s · %d chars"):format(model_id, #text))
        end,
        on_done = function(text)
          show_indicator(("muse: writing %s · %d chars"):format(model_id, #text))
          write_animated(text, M.opts.animate_cps, function()
            clear_indicator()
          end)
        end,
        on_error = function(err)
          clear_indicator()
          vim.notify("muse: " .. err, vim.log.levels.ERROR)
        end,
      })
    end,
    on_cancel = function()
      clear_indicator()
    end,
  })
end

return M
