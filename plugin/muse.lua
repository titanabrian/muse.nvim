-- plugin/muse.lua runs automatically on startup.
-- It registers user-facing commands; the actual logic lives in lua/muse/.

if vim.g.loaded_muse then
  return
end
vim.g.loaded_muse = true

vim.api.nvim_create_user_command("Muse", function(opts)
  require("muse").run({
    line1 = opts.line1,
    line2 = opts.line2,
    has_range = opts.range > 0,
  })
end, {
  range = true,
  desc = "Muse: AI-edit the current line or visual selection via Claude Code",
})
