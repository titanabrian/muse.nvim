# muse.nvim

Inline AI code edits in Neovim. Strategy-based so the AI backend is swappable. Ships with a Claude Code strategy that streams responses live into the buffer.

Select code, type a prompt, watch Claude rewrite the selection in place.

## Requirements

- Neovim **0.10+** (uses `vim.system` with streaming stdout)
- The backend's CLI on `$PATH` — for the default Claude strategy that's `claude` ([Claude Code](https://docs.claude.com/en/docs/claude-code/overview))

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "titanabrian/muse.nvim",
  cmd = "Muse",
  keys = {
    { "<leader>mm", ":Muse<cr>", mode = { "n", "x" }, desc = "Muse" },
  },
  opts = {
    strategy = "claude",
    default_model = "sonnet",
    stream = true,
    claude = {
      cmd = "claude",
      extra_args = {},
    },
  },
}
```

Or during local development:

```lua
{ dir = "~/repository/muse.nvim", cmd = "Muse", keys = { { "<leader>mm", ":Muse<cr>", mode = { "n", "x" } } }, opts = {} }
```

## Usage

1. Visual-select a block (or stay on a single line).
2. `:Muse` or `<leader>mm`.
3. A floating prompt opens. The title shows the current model and the available shortcuts.
4. Type what you want — e.g. `convert to async/await`, `add exhaustive error handling`, `extract to a helper function`.
5. `<CR>` (normal) or `<C-s>` (insert) sends it. `<Esc>` / `q` cancels.
6. Output streams into the buffer, replacing the selection in place. `u` undoes.

### Keys inside the prompt window

| Key | Mode | Action |
|---|---|---|
| `<CR>` | normal | Submit |
| `<C-s>` | insert | Submit without leaving insert mode |
| `<C-l>` | any | Cycle model (Sonnet → Opus → Haiku) |
| `<Esc>` / `q` | normal | Cancel |

## Configuration

```lua
require("muse").setup({
  -- Backend strategy: file under lua/muse/strategies/<name>.lua
  strategy = "claude",

  -- Model id passed to the strategy (pre-selected in the prompt; cycle with <C-l>)
  default_model = "sonnet",

  -- Stream output into the buffer as it arrives. Set false for a single replace at the end.
  stream = true,

  -- Strategy-specific config (nested under the strategy name).
  claude = {
    cmd = "claude",
    extra_args = {},  -- e.g. { "--allowedTools", "Read,Bash" }
  },
})
```

## Architecture

```
:Muse  ──>  lua/muse/init.lua        -- orchestrator: captures range, drives UI + strategy,
                                     --  writes streamed chunks back into the buffer
               │
               ├──>  lua/muse/prompt.lua       -- floating window, model cycle, keymaps
               │
               └──>  lua/muse/strategies/*.lua -- backend implementations; must export
                                                 `run(opts)` and `models = { { id, label } }`
```

### Writing a custom strategy

Create `lua/muse/strategies/<name>.lua`:

```lua
local M = {}

M.models = {
  { id = "default", label = "My Model" },
}

function M.run(opts)
  -- opts = { prompt, context, model, stream, config, on_chunk, on_done, on_error }
  -- Call opts.on_chunk(text) with cumulative snapshots as they arrive (optional).
  -- Call opts.on_done(text) exactly once with the final text.
  -- Call opts.on_error(msg) on failure (mutually exclusive with on_done).
end

return M
```

Then in your setup:

```lua
require("muse").setup({ strategy = "<name>" })
```

## Roadmap

- [x] Strategy pattern (swappable backends)
- [x] In-prompt model selector (`<C-l>` to cycle)
- [x] Streaming output (live buffer updates)
- [x] Progress indicator (chars received)
- [ ] Diff preview before accepting
- [ ] Multi-buffer context (send open buffers alongside the selection)

## License

MIT
