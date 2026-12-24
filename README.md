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

Project file metadata is checked asynchronously in batches of up to 16 paths.
Files are read asynchronously and parsed one at a time in discovery order, so
duplicate definitions keep the same precedence even when metadata requests
finish out of order. Each path is checked at most once per scan. Unchanged
files reuse cached definitions and includes. Files without potential definitions
skip Tree-sitter, and files that also lack includes skip the parsing delay.
Dynamic snippets are only replaced when their definitions change. Switching
projects cancels outstanding scans before restoring cached snippets.
The `User VscodeLatexSnippetsReloaded` event is emitted when a project
scan finishes, including when the definitions are unchanged.

`commands.json` and `environments.json` are always loaded. Package filters only
apply to package and document-class snippets detected by VimTeX. Package
snippets are registered only for the `tex` and `plaintex` filetypes, and the
active package set is replaced when switching between VimTeX projects.

The loader prepares triggers, descriptions and priorities for completion.
LuaSnip initializes expansion options and nodes on demand. Each filetype gets
its own registration and each expansion gets its own nodes. With LuaSnip's
duplicate loader support, both filetypes reuse the same parsed template.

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
nvim --headless -u NONE -l tests/benchmark_packages.lua
VLS_ALL=1 nvim --headless -u NONE -l tests/benchmark_packages.lua
```

The scripts use `stdpath("data") .. "/lazy/LuaSnip"` by default; set
`LUASNIP_PATH` to use another checkout. The benchmark measures a project with
100 included files and 300 custom commands, then ten saves that only change
prose. It reports elapsed time, filesystem calls and dynamic snippet
registrations. Set `VLS_MODULE` to a previous version of the plugin's Lua file
to compare implementations against the same fixture.

The package benchmark loads 16 packages and reports setup and loading time,
Lua heap and resident memory growth, and median LuaSnip match times for
`equation` and an unmatched trigger. It expands each package snippet once for
`tex` and then for `plaintex`, and repeats a sample of 500 per filetype. The
combined time sums package loading and initial expansions for both filetypes.
`VLS_ALL=1` loads all package and class files and skips the expansion loop.
This stress test can use several GiB on older versions. Neither benchmark
includes a completion engine or menu rendering.
