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
---@field claude table                 Claude strategy config (cmd, extra_args, …)
M.opts = {
  strategy = "claude",
  default_model = "sonnet",
  stream = true,
  claude = {
    cmd = "claude",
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

-- Strip leading/trailing markdown code fences from model output.
-- Written to be streaming-friendly: strips opening fence even when closing hasn't arrived yet.
local function strip_code_fences(text)
  text = (text or ""):gsub("\r\n", "\n")
  local lines = vim.split(text, "\n", { plain = true })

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

  -- As streaming chunks arrive we replace the original range with the accumulated text.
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

  require("muse.prompt").open({
    models = strategy.models,
    initial_model = M.opts.default_model,
    on_submit = function(prompt, model_id)
      show_indicator("muse: contacting " .. model_id .. "…")

      strategy.run({
        prompt = prompt,
        context = context,
        model = model_id,
        stream = M.opts.stream,
        config = strategy_config,
        on_chunk = function(text)
          show_indicator(("muse: streaming %s · %d chars"):format(model_id, #text))
          if M.opts.stream then
            write_to_buffer(text)
          end
        end,
        on_done = function(text)
          clear_indicator()
          write_to_buffer(text)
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
