# calls.nvim

A function's LSP call hierarchy in two floating windows, one over the other:
the tree above, and below it the source round the row the cursor is on.

Needs Neovim 0.11+ and a language server that answers
`textDocument/prepareCallHierarchy`. No dependencies.

## Setup

Put the directory on the runtimepath, then map what you want:

```lua
vim.opt.rtp:prepend('C:/src/calls.nvim')

local calls = require('calls')
vim.keymap.set('n', '<leader>ci', calls.incoming) -- who calls it
vim.keymap.set('n', '<leader>co', calls.outgoing) -- what it calls
vim.keymap.set('n', '<leader>cr', calls.resume)   -- the last one, as it was left
```

## In the tree

| Key              | Does                                             |
| ---------------- | ------------------------------------------------ |
| `l`, `<Tab>`     | open the function (`<Tab>` closes one that is open) |
| `L`              | open it and all those under it                   |
| `h`              | close it, or go to the one it is under           |
| `<CR>`           | go to the row's place, and close                 |
| `s`              | the other way round: callers, or callees         |
| `<C-d>`, `<C-u>` | scroll the source                                |
| `<C-w>`          | go into the source window                        |
| `q`, `<Esc>`     | close                                            |

In the source window everything moves as in any buffer; `<C-w>` goes back to
the tree, `<CR>` goes to the cursor's place in the file and closes, and `q` or
`<Esc>` closes.

A caller is shown where it calls the function it is under; a function called,
where it is. What is under a function outside the current directory is asked
about only when it is opened.

## Calls through an interface

A call made through an interface or a base class is a call of the member
declared there, and a server does not report it as a call of a function that
implements or overrides that member. So among a function's callers the tree
also shows those members, marked `(interface member)` or `(base member)`, with
their own callers under them:

```
▾ IlSpyUsagesCommand<T, TResponse>.Execute()
  ▾ INavigationCommand<T>.Execute()  (interface member)
    ▾ NavigationHandlerBase<TRequest, TResponse>.Handle(TRequest)
```

This needs a server that also answers `textDocument/prepareTypeHierarchy` and
`textDocument/documentSymbol` (Roslyn does); with one that does not, the tree
is as the server's call hierarchy gives it.

The row's line stays highlighted in the source wherever it is scrolled to, with
`CallsLine` (linked to `Visual`) and its number with `CallsLineNr` (linked to
`CursorLineNr`); the call itself is marked with `Search`.

## Options

```lua
local calls = require('calls')
calls.depth = math.huge    -- levels shown at first, and under a function opened with L
calls.max_requests = 500   -- functions the server is asked about at most for them
```
