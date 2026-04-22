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

  -- Request streaming from the strategy. (Note: `claude -p` emits one complete
  -- snapshot rather than token deltas, so the visible "typing" effect is produced
  -- by animate_cps below, not by actual token streaming.)
  stream = true,

  -- Typewriter animation speed for the final result (chars/sec). 0 = instant replace.
  animate_cps = 800,

  -- Send the whole buffer (with the selection marked) so the model sees imports,
  -- existing helpers, and codebase style. Falls back to a window when the file
  -- exceeds `max_file_lines` to protect against blowing the context window.
  include_file_context = true,
  max_file_lines = 2000,
  context_window_lines = 200,

  -- Strategy-specific config (nested under the strategy name).
  claude = {
    cmd = "claude",
    extra_args = {},  -- passed through to `claude` verbatim
    -- cwd = nil,     -- defaults to "/tmp" to skip per-project memory/skills/hooks.
                      -- Set to vim.fn.getcwd() if you want project context instead.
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

### How the Claude strategy talks to `claude`

`claude -p` is a general agent with tools (Read, Bash, etc.) and an agentic system prompt that can produce chatter like *"Let me check the current README first."* before it transforms code. The strategy reshapes it into a pure transformer by:

- Appending a strict system prompt (`--append-system-prompt`) that says: output raw code only, no prose, no fences, no tool use, no clarifying questions.
- Disabling tools (`--disallowed-tools Bash,Read,Write,Edit,Glob,Grep,WebFetch,WebSearch`).
- Capping to a single turn (`--max-turns 1`).
- Running from `/tmp` (not your project cwd) so Claude Code doesn't load project memory, skills, hooks, or the ~16k tokens of session context that come with those — which are useless for code transforms and cost multiple seconds of startup.
- Wrapping the user's prompt in `INSTRUCTION:` / `CODE BLOCK:` sections so the model sees the intent and the code as distinct inputs.
- Parsing `--output-format stream-json --verbose` events for progress indicators and the final `result` text.

### About "streaming"

`claude -p` does not emit token-by-token deltas — it emits one `assistant` event with the full completed response. So true streaming isn't available in non-interactive mode. To give you the *visual* of a live typewriter, muse reveals the final response progressively at `animate_cps` chars/sec. It's cosmetic; the underlying Claude call is single-shot.

### File context

By default the strategy sends the whole buffer to the model with `<<<SELECTION_START>>>` and `<<<SELECTION_END>>>` markers bracketing the region to edit. The system prompt tells Claude:

- Your output replaces *only* what's between the markers.
- Use the rest of the file as reference — imports, existing helpers, naming conventions, formatting style.

So a prompt like "create isPrime function" in an empty line of a TypeScript file will now produce TypeScript that matches the file's existing import style and conventions.

For files larger than `max_file_lines` (default 2000), muse falls back to sending only a window of `context_window_lines` (default 200) lines before and after the selection, so a 50k-line file doesn't blow the context window.

Set `include_file_context = false` to revert to selection-only prompts.

### Writing a custom strategy

Create `lua/muse/strategies/<name>.lua`:

```lua
local M = {}

M.models = {
  { id = "default", label = "My Model" },
}

function M.run(opts)
  -- opts = {
  --   prompt, context, file_meta,    -- user prompt, selected code, buffer metadata
  --   model, stream, config,         -- model id, stream request, strategy config
  --   on_chunk, on_done, on_error,   -- callbacks
  -- }
  --
  -- file_meta = { filename: string|nil, filetype: string|nil }
  -- Use it to tell the backend which language to target when the selection is
  -- empty or ambiguous (e.g. a .ts file means "emit TypeScript").
  --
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
- [x] System-prompt hardening (no chatter, no tools)
- [ ] Diff preview before accepting
- [ ] Cancel mid-stream
- [ ] Multi-buffer context (send open buffers alongside the selection)

## License

MIT
