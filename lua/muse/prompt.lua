-- muse.nvim/lua/muse/prompt.lua
-- Floating prompt window. Lets the user type a prompt and cycle model choices
-- before submitting. Model list is owned by the strategy; this module is purely UI.

local M = {}

---@class MuseModelChoice
---@field id string      -- value passed to the strategy (e.g. "sonnet")
---@field label string   -- human label

---@class MusePromptOpts
---@field models MuseModelChoice[]
---@field initial_model string|nil         -- id to preselect; falls back to models[1]
---@field on_submit fun(prompt: string, model_id: string)
---@field on_cancel fun()|nil

---@param opts MusePromptOpts
function M.open(opts)
  local models = opts.models
  if not models or #models == 0 then
    vim.notify("muse.prompt: no models provided", vim.log.levels.ERROR)
    if opts.on_cancel then opts.on_cancel() end
    return
  end

  -- Preselect requested model, else first.
  local idx = 1
  if opts.initial_model then
    for i, m in ipairs(models) do
      if m.id == opts.initial_model then
        idx = i
        break
      end
    end
  end

  local buf = vim.api.nvim_create_buf(false, true) -- unlisted, scratch
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"

  local width = math.min(80, math.floor(vim.o.columns * 0.8))
  local height = 8
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  local function make_title()
    return (" Muse · %s   <C-l>=model  <CR>=send  <Esc>=cancel "):format(models[idx].label)
  end

  -- pcall: another plugin's BufLeave/WinLeave autocmd could throw.
  local ok, win_or_err = pcall(vim.api.nvim_open_win, buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = make_title(),
    title_pos = "center",
  })
  if not ok then
    vim.notify(
      "muse: failed to open prompt window: " .. tostring(win_or_err) .. "\n"
        .. "Usually caused by another plugin's BufLeave/WinLeave autocmd.",
      vim.log.levels.ERROR
    )
    if opts.on_cancel then opts.on_cancel() end
    return
  end
  local win = win_or_err

  vim.cmd.startinsert()

  local closed = false
  local function close()
    if closed then return end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  local function submit()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local prompt = table.concat(lines, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
    local model_id = models[idx].id
    close()
    if prompt == "" then
      vim.notify("muse: empty prompt, aborting", vim.log.levels.WARN)
      if opts.on_cancel then opts.on_cancel() end
      return
    end
    opts.on_submit(prompt, model_id)
  end

  local function cancel()
    close()
    if opts.on_cancel then opts.on_cancel() end
  end

  local function cycle_model()
    idx = idx % #models + 1
    -- Rewrite the floating window title so the new model shows immediately.
    pcall(vim.api.nvim_win_set_config, win, { title = make_title(), title_pos = "center" })
  end

  -- <C-l> = cycle model (avoiding <C-m> which terminals alias to <CR>)
  vim.keymap.set({ "n", "i" }, "<C-l>", cycle_model, { buffer = buf, nowait = true })
  vim.keymap.set("n", "<CR>", submit, { buffer = buf, nowait = true })
  vim.keymap.set("i", "<C-s>", submit, { buffer = buf, nowait = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, nowait = true })
  vim.keymap.set("n", "q", cancel, { buffer = buf, nowait = true })
end

return M
