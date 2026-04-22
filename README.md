# muse.nvim

Inline AI code edits in Neovim, powered by the [Claude Code](https://docs.claude.com/en/docs/claude-code/overview) CLI.

Select code in visual mode (or invoke on the current line), type a prompt in a floating window, and your selection is replaced with Claude's output.

## Requirements

- Neovim **0.10+** (uses `vim.system`)
- The `claude` CLI on your `$PATH`

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "titanabrian/muse.nvim",
  cmd = "Muse",
  keys = {
    { "<leader>mm", ":Muse<cr>", mode = { "n", "x" }, desc = "Muse" },
  },
  opts = {},
}
```

Or during local development:

```lua
{
  dir = "~/repository/muse.nvim",
  cmd = "Muse",
  keys = {
    { "<leader>mm", ":Muse<cr>", mode = { "n", "x" }, desc = "Muse" },
  },
  opts = {},
}
```

## Usage

1. Select a code block in visual mode (or just position the cursor on a line).
2. Run `:Muse` (or press your configured keymap).
3. A floating prompt appears. Type what you want Claude to do — e.g. `convert to async/await`.
4. Press `<CR>` in normal mode (or `<C-s>` in insert mode) to submit.
5. The selection is replaced with Claude's response once it arrives.

Cancel with `<Esc>` or `q` while the prompt is open. Undo the result with `u`.

## Configuration

```lua
require("muse").setup({
  claude_cmd = "claude",     -- CLI binary name / path
  model = nil,               -- e.g. "claude-sonnet-4-6" to force a model
  extra_args = {},           -- extra flags appended to the claude invocation
})
```

## Roadmap

- [ ] Streaming output via `--output-format stream-json`
- [ ] Diff preview before accepting the change
- [ ] Multi-file context (e.g. send open buffers alongside the selection)

## License

MIT
