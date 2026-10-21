# vscode-latex-snippets

LuaSnip loader for the package-aware snippets in this repository. It uses the
VimTeX project state to select package snippets and discovers project-local
`\\newcommand` definitions in the background.

```lua
require("vscode-latex-snippets").setup({
  pkgs_included = {}, -- Lua patterns; empty means all detected packages
  pkgs_excluded = {}, -- Lua patterns; exclusions take precedence
  dynamic_commands = true, -- set false to disable project command scanning
  debounce = 100, -- milliseconds before a reload starts
  scan_interval = 1, -- minimum milliseconds between parsing files (including I/O waits)
})
```

Project file metadata and contents are read asynchronously, and files are parsed
one at a time to keep Neovim responsive on slow filesystems such as WSL-mounted
NTFS. Each path is checked at most once per scan. Unchanged files reuse cached
definitions and includes without the per-file timer delay. Dynamic snippets are
only replaced when their definitions change, and their nodes are built on first
expansion. Switching projects cancels outstanding scans before restoring cached
snippets. The `User VscodeLatexSnippetsReloaded` event is emitted when a project
scan finishes, including when the definitions are unchanged.

`commands.json` and `environments.json` are always loaded. Package filters only
apply to package and document-class snippets detected by VimTeX. Package
snippets are registered only for the `tex` and `plaintex` filetypes, and the
active package set is replaced when switching between VimTeX projects.

## Requirements

- Neovim 0.10 or newer
- LuaSnip
- VimTeX
- The Tree-sitter LaTeX parser when `dynamic_commands` is enabled

## Development

Run the integration tests and the repeatable project-scan benchmark from this
directory with LuaSnip and the Tree-sitter LaTeX parser installed:

```sh
nvim --headless -u NONE -l tests/run.lua
nvim --headless -u NONE -l tests/benchmark.lua
```

The scripts use `stdpath("data") .. "/lazy/LuaSnip"` by default; set
`LUASNIP_PATH` to use another checkout. The benchmark measures a project with
100 included files and 300 custom commands, then ten saves that only change
prose. It reports elapsed time, filesystem calls and dynamic snippet
registrations. Set `VLS_MODULE` to a previous version of the plugin's Lua file
to compare implementations against the same fixture.
