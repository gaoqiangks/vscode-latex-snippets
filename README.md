# vscode-latex-snippets

LuaSnip loader for the package-aware snippets in this repository. It uses the
VimTeX project state to select package snippets and discovers project-local
`\newcommand` definitions in the background.

```lua
require("vscode-latex-snippets").setup({
  pkgs_included = {}, -- Lua patterns; empty means all detected packages
  pkgs_excluded = {}, -- Lua patterns; exclusions take precedence
  blink = false, -- enable the dedicated blink.cmp source described below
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

`commands.json` and `environments.json` are always loaded. Package filters apply
to package and document-class snippets. The default loader registers snippets
only for the `tex` and `plaintex` filetypes and replaces the active package
set when switching between VimTeX projects.

The loader prepares triggers, descriptions and priorities for completion.
LuaSnip initializes expansion options and nodes on demand. Each filetype gets
its own registration and each expansion gets its own nodes. With LuaSnip's
duplicate loader support, both filetypes reuse the same parsed template.

## Indexed completion with blink.cmp

Set `blink = true` in this plugin's setup and add the provider to blink.cmp
1.x. This example keeps other completion sources, including LuaSnip snippets
from other plugins.

```lua
-- In the blink.cmp options table
sources = {
  per_filetype = {
    tex = { "latex_snippets", inherit_defaults = true },
    plaintex = { "latex_snippets", inherit_defaults = true },
  },
  providers = {
    latex_snippets = { module = "vscode-latex-snippets.blink" },
  },
},
```

- **Automatic completion** searches project commands, detected packages, the
  document class and the base snippets. It uses word starts and subsequences,
  so `frc` can match `frac`. Project switches reuse unchanged package data.
- **Manual completion** also searches unreferenced packages by case-insensitive
  prefix. Type two or more letters for prefix search. A single letter matches
  single-letter triggers in the catalog. Up to 100 additional matches are
  returned, including all exact variants even when they exceed this limit.
  Package filters still apply. Accepting a result does not edit the preamble.
- The first manual search with a nonempty query validates or builds a
  MessagePack catalog under `stdpath("cache")/vscode-latex-snippets` in a
  background worker. Each new session checks file size and modification time
  and only decodes changed JSON files to update the catalog. Each query opens
  just its prefix bucket. The provider reads an inactive package's body when
  previewing or accepting a match.
- The provider creates ordinary LuaSnip objects on acceptance. This plugin's
  ordinary triggers are unavailable to LuaSnip's direct expansion mappings
  in this mode. Autosnippets remain registered. Leave `blink = false` for
  direct expansion or nvim-cmp.

Blink's default show action may skip a request when the menu is already
visible. To force a manual search in that case, call
`require("blink.cmp").show({ providers = { "latex_snippets" } })`.
Custom menu formatters can use `item.data.package` (absent for project
commands), `priority`, `latex_exact` and `latex_rank`. Ranks 1 through 4 denote
project commands, active packages, base snippets and unreferenced packages.
The provider's `sortText` orders snippets by descending LuaSnip priority,
then by trigger. The rank and exact-match fields are metadata only.

Integrations that already know the exact package set can pass a name-keyed
table as the third argument to `reload_snippets(bufnr, force, packages)`.
This keeps the VimTeX buffer state intact.

## Requirements

- Neovim 0.10 or newer
- LuaSnip
- VimTeX
- The Tree-sitter LaTeX parser when `dynamic_commands` is enabled

## Development

Run the integration tests and benchmarks from this directory with LuaSnip
and the Tree-sitter LaTeX parser installed.

```sh
nvim --headless -u NONE -l tests/run.lua
nvim --headless -u NONE -l tests/blink.lua
nvim --headless -u NONE -l tests/benchmark_blink.lua
nvim --headless -u NONE -l tests/benchmark.lua
nvim --headless -u NONE -l tests/benchmark_packages.lua
VLS_ALL=1 nvim --headless -u NONE -l tests/benchmark_packages.lua
```

The scripts use `stdpath("data") .. "/lazy/LuaSnip"` by default. Set
`LUASNIP_PATH` to use another checkout. The scan benchmark measures a project with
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
This stress test can use several GiB on older versions.

The Blink benchmark calls the dedicated source with the same 16 packages,
then searches the full catalog. It separates first requests from 51 repeat
requests per query. Use an empty `XDG_CACHE_HOME` to measure a cold build.
These timings exclude Blink sorting, rendering and other providers.
