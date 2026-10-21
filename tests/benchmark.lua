local h = dofile("tests/helpers.lua")
local uv = vim.uv or vim.loop

h.run(function()
	local counts = { stat = 0, sync_stat = 0, read = 0, registrations = 0 }
	local original_stat, original_read = uv.fs_stat, uv.fs_read
	uv.fs_stat = function(path, callback)
		counts.stat = counts.stat + 1
		if not callback then
			counts.sync_stat = counts.sync_stat + 1
		end
		return original_stat(path, callback)
	end
	uv.fs_read = function(...)
		counts.read = counts.read + 1
		return original_read(...)
	end
	local original_add = h.luasnip.add_snippets
	h.luasnip.add_snippets = function(ft, snippets, opts)
		if opts and opts.key and opts.key:match("^dynamic_latex_defs") then
			counts.registrations = counts.registrations + 1
		end
		return original_add(ft, snippets, opts)
	end

	local lines = {}
	for i = 1, 300 do
		-- Tree-sitter accepts control words containing letters only.
		local name = "bench" .. string.char(97 + math.floor((i - 1) / 26), 97 + (i - 1) % 26)
		lines[#lines + 1] = "\\newcommand{\\" .. name .. "}[2]{#1 + #2}"
	end
	for i = 1, 100 do
		local chapter = "chapter" .. i
		lines[#lines + 1] = "\\input{" .. chapter .. "}"
		h.write(h.directory .. "/" .. chapter .. ".tex", { "Some text and $x + y$." })
	end
	local bufnr = h.project("benchmark", lines, { amsmath = true, amssymb = true })
	h.plugin.setup({ scan_interval = 1 })
	local started = uv.hrtime()
	h.reload(bufnr, true)
	local initial_ms = (uv.hrtime() - started) / 1e6
	assert(#h.plugin.new_commands == 300, "Expected 300 benchmark definitions")

	for key in pairs(counts) do
		counts[key] = 0
	end
	local elapsed = {}
	for i = 1, 10 do
		-- Saving prose invalidates that file but should preserve the command set.
		local path = h.directory .. "/chapter1.tex"
		h.write(path, { "Updated prose " .. i .. "." })
		h.plugin.command_cache[path] = nil
		started = uv.hrtime()
		h.reload(bufnr, true)
		elapsed[#elapsed + 1] = (uv.hrtime() - started) / 1e6
	end
	table.sort(elapsed)
	print(vim.json.encode({
		initial_ms = initial_ms,
		prose_save_median_ms = (elapsed[5] + elapsed[6]) / 2,
		prose_saves = #elapsed,
		counts = counts,
	}))
end)
