local h = dofile("tests/helpers.lua")
local uv = vim.uv or vim.loop
local plugin, luasnip = h.plugin, h.luasnip

local function equal(actual, expected, message)
	assert(vim.deep_equal(actual, expected), (message or "Values differ") .. ": " .. vim.inspect(actual))
end

local function find_snippet(filetype, trigger)
	for _, snippet in ipairs(luasnip.get_snippets(filetype)) do
		if snippet.trigger == trigger and not snippet.invalidated then
			return snippet
		end
	end
end

local function definitions()
	local result = {}
	for _, definition in ipairs(plugin.new_commands or {}) do
		result[definition.cmd] = { definition.argc or 0, definition.implementation }
	end
	return result
end

h.run(function()
	local stats, reads, registrations, synchronous_io, open_files = {}, 0, 0, 0, 0
	local warnings = {}
	local original_notify = vim.notify
	vim.notify = function(message, level, opts)
		if level and level >= vim.log.levels.WARN then
			warnings[#warnings + 1] = message
		end
		return original_notify(message, level, opts)
	end
	local original_stat, original_read = uv.fs_stat, uv.fs_read
	local original_open, original_close = uv.fs_open, uv.fs_close
	local project_fds = {}
	uv.fs_stat = function(path, callback)
		if path:sub(1, #h.directory) == h.directory then
			stats[path] = (stats[path] or 0) + 1
			if not callback then
				synchronous_io = synchronous_io + 1
			end
		end
		return original_stat(path, callback)
	end
	uv.fs_open = function(path, flags, mode, callback)
		if path:sub(1, #h.directory) ~= h.directory then
			return original_open(path, flags, mode, callback)
		end
		assert(callback, "Project opens must be asynchronous")
		return original_open(path, flags, mode, function(err, fd)
			if fd then
				project_fds[fd] = true
				open_files = open_files + 1
			end
			callback(err, fd)
		end)
	end
	uv.fs_read = function(fd, size, offset, callback)
		if project_fds[fd] then
			assert(callback, "Project reads must be asynchronous")
			reads = reads + 1
		end
		return original_read(fd, size, offset, callback)
	end
	uv.fs_close = function(fd, callback)
		if project_fds[fd] then
			assert(callback, "Project closes must be asynchronous")
			return original_close(fd, function(err)
				project_fds[fd] = nil
				open_files = open_files - 1
				callback(err)
			end)
		end
		return original_close(fd, callback)
	end
	local original_add = luasnip.add_snippets
	luasnip.add_snippets = function(ft, snippets, opts)
		if opts and opts.key and opts.key:match("^dynamic_latex_defs") then
			registrations = registrations + 1
		end
		return original_add(ft, snippets, opts)
	end

	local passed = 0
	local function test(name, fn)
		stats, reads, registrations, synchronous_io = {}, 0, 0, 0
		fn()
		equal(open_files, 0, "Project file descriptors must be closed")
		equal(warnings, {}, "Unexpected warnings")
		passed = passed + 1
		print("ok - " .. name)
	end

	local main_lines = {
		"\\newcommand{\\rootmacro}[2]{#1 + #2}",
		"\\newcommand{\\literal}{cost \\$ and $x$}",
		"\\input{chapter}",
		"\\input{chapter}",
		"\\import{sections/}{sub}",
		"% \\input{ignored}",
		"\\% \\input{escaped}",
		"\\\\% \\input{ignored}",
	}
	local main, main_path = h.project("main", main_lines, { amsmath = true })
	vim.fn.mkdir(h.directory .. "/sections", "p")
	h.write(h.directory .. "/chapter.tex", { "\\newcommand{\\childmacro}{child}", "\\input{main}" })
	h.write(h.directory .. "/sections/sub.tex", { "\\input{shared}" })
	h.write(h.directory .. "/shared.tex", { "\\newcommand{\\sharedmacro}[1]{#1}" })
	h.write(h.directory .. "/escaped.tex", { "\\newcommand{\\escapedmacro}{escaped}" })
	h.write(h.directory .. "/ignored.tex", { "\\newcommand{\\ignoredmacro}{ignored}" })
	plugin.setup({ debounce = 5, scan_interval = 1 })

	test("matching and reading documentation do not initialize expansion options", function()
		local tex = assert(find_snippet("tex", "equation"))
		local plain = assert(find_snippet("plaintex", "equation"))
		assert(tex.id ~= plain.id)
		for _, entry in ipairs({ tex, plain }) do
			assert(entry:matches("equation") and not entry:matches("notequation"))
			equal(entry.priority, 13000)
			equal(entry:get_docstring(), "\\begin{equation}\n\t$1\n\\end{equation}")
			equal(luasnip.snippet_source.get(entry).file, plugin.snippets_dir .. "/environments.json")
		end
		equal(rawget(tex, "child_ext_opts"), nil)
		equal(rawget(tex, "_snippet"), nil)
	end)

	test("environment indentation follows the expanding buffer's shiftwidth", function()
		local equation = assert(find_snippet("tex", "equation"))
		local base = string.rep(" ", 14)
		for _, width in ipairs({ 4, 2, 0 }) do
			local buf = vim.api.nvim_create_buf(false, true)
			vim.api.nvim_set_current_buf(buf)
			vim.bo[buf].expandtab = true
			vim.bo[buf].shiftwidth = width
			vim.bo[buf].tabstop = 8
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, { base })
			luasnip.snip_expand(equation, { pos = { 0, #base } })
			local indent = base .. string.rep(" ", width == 0 and 8 or width)
			equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
				base .. "\\begin{equation}",
				indent,
				base .. "\\end{equation}",
			})
			local field = luasnip.session.current_nodes[buf]
			equal(field.pos, 1)
			equal(field.mark:pos_begin_raw(), { 1, #indent })
			luasnip.unlink_current()
		end
	end)

	test("missing package files do not invalidate completion caches", function()
		local missing = h.project("missing", {}, { vlsmissing = true })
		local refreshes = 0
		local id = vim.api.nvim_create_autocmd("User", {
			pattern = "LuasnipSnippetsAdded",
			callback = function()
				refreshes = refreshes + 1
			end,
		})
		h.reload(missing, true)
		refreshes = 0
		plugin.reload_snippets(missing)
		vim.api.nvim_del_autocmd(id)
		equal(refreshes, 0)
	end)

	test("prose and include-only files skip Tree-sitter without losing declaration variants", function()
		local root = h.project("includes", {
			"\\subfile{prose}",
			"\\subimport{sections/}{operator}",
			"\\subinputfrom{sections/}{robust}",
			"\\subincludefrom{sections/}{renew}",
		})
		h.write(h.directory .. "/prose.tex", { "\\subsection{Text} and $a \\subset b$." })
		h.write(h.directory .. "/sections/operator.tex", { "\\DeclareMathOperator{\\rankmacro}{rank}" })
		h.write(h.directory .. "/sections/robust.tex", { "\\DeclareRobustCommand{\\robustmacro}{robust}" })
		h.write(h.directory .. "/sections/renew.tex", { "\\renewcommand*{\\renewmacro}[1]{#1}" })
		local original_parser = vim.treesitter.get_string_parser
		local parses = 0
		vim.treesitter.get_string_parser = function(...)
			parses = parses + 1
			return original_parser(...)
		end
		h.reload(root, true)
		vim.treesitter.get_string_parser = original_parser
		equal(parses, 3)
		equal(definitions(), {
			["\\rankmacro"] = { 0, "{rank}" },
			["\\robustmacro"] = { 0, "{robust}" },
			["\\renewmacro"] = { 1, "{#1}" },
		})
	end)

	test("out-of-order metadata results preserve the first definition across batches", function()
		local lines = {}
		for i = 1, 35 do
			lines[i] = "\\input{batch" .. i .. "}"
			h.write(h.directory .. "/batch" .. i .. ".tex", { "\\newcommand{\\batchmacro}{" .. i .. "}" })
		end
		lines[#lines + 1] = lines[1]
		local root = h.project("batch", lines)
		local first = h.directory .. "/batch1.tex"
		local traced_stat, resume = uv.fs_stat, nil
		uv.fs_stat = function(path, callback)
			if path ~= first then
				return traced_stat(path, callback)
			end
			return traced_stat(path, function(err, stat)
				resume = function()
					callback(err, stat)
				end
			end)
		end
		local events = h.events
		plugin.reload_snippets(root, true)
		assert(vim.wait(1000, function()
			return resume ~= nil and stats[h.directory .. "/batch2.tex"] ~= nil
		end, 1))
		equal(stats[h.directory .. "/batch35.tex"], nil, "Concurrency must be bounded")
		uv.fs_stat = traced_stat
		resume()
		assert(vim.wait(5000, function()
			return h.events > events
		end, 1))
		equal(definitions()["\\batchmacro"], { 0, "{1}" })
		equal(stats[first], 1)
		equal(reads, 36)
	end)

	test("recursive includes, comments, cycles and one asynchronous stat per path", function()
		h.reload(main, true)
		equal(definitions(), {
			["\\rootmacro"] = { 2, "{#1 + #2}" },
			["\\literal"] = { 0, "{cost \\$ and $x$}" },
			["\\childmacro"] = { 0, "{child}" },
			["\\sharedmacro"] = { 1, "{#1}" },
			["\\escapedmacro"] = { 0, "{escaped}" },
		})
		for path, count in pairs(stats) do
			equal(count, 1, "Repeated stat for " .. path)
		end
		equal(synchronous_io, 0)
		equal(stats[h.directory .. "/ignored.tex"], nil)
		equal(registrations, 2)
		assert(plugin.packages.amsmath, "Detected packages must still load")
	end)

	test("lazy dynamic snippets expand correctly with independent filetype ids", function()
		local tex, plain = find_snippet("tex", "rootmacro"), find_snippet("plaintex", "rootmacro")
		assert(tex and plain and tex ~= plain and tex.id ~= plain.id)
		equal(rawget(tex, "_snippet"), nil, "Snippet should stay lazy until expansion")
		equal(rawget(plain, "_snippet"), nil)
		local scratch = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_set_current_buf(scratch)
		luasnip.snip_expand(tex:copy())
		equal(vim.api.nvim_buf_get_lines(scratch, 0, -1, false), { "\\rootmacro{}{}" })
		assert(luasnip.jumpable(1), "Argument placeholders must remain jumpable")
		luasnip.unlink_current()
		equal(rawget(plain, "_snippet"), nil, "Expanding tex must not instantiate plaintex")
		local tex_copy, plain_copy = tex:copy(), plain:copy()
		equal(tex_copy.id, tex.id)
		equal(plain_copy.id, plain.id)
		assert(tex_copy.insert_nodes[1] ~= plain_copy.insert_nodes[1])
		assert(plain:matches("rootmacro"))
		vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "" })
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		luasnip.snip_expand(find_snippet("tex", "literal"):copy())
		equal(vim.api.nvim_buf_get_lines(scratch, 0, -1, false), { "\\literal" })
		luasnip.unlink_current()
	end)

	test("saving prose preserves snippet identities and re-reads only the saved file", function()
		local previous = find_snippet("tex", "rootmacro")
		main_lines[#main_lines + 1] = "Changed prose, unchanged commands."
		h.write(main_path, main_lines)
		plugin.command_cache[main_path] = nil
		h.reload(main, true)
		equal(registrations, 0)
		equal(reads, 1)
		equal(synchronous_io, 0)
		assert(find_snippet("tex", "rootmacro") == previous)
		for path, count in pairs(stats) do
			equal(count, 1, "Repeated stat for " .. path)
		end
	end)

	test("BufWritePost updates changed definitions and retires old snippets", function()
		local previous = find_snippet("tex", "rootmacro")
		local previous_plain = find_snippet("plaintex", "rootmacro")
		main_lines[1] = "\\newcommand{\\rootmacro}[3]{#1 + #2 + #3}"
		h.write(main_path, main_lines)
		local events = h.events
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = main })
		assert(vim.wait(5000, function()
			return h.events > events
		end, 1))
		equal(definitions()["\\rootmacro"], { 3, "{#1 + #2 + #3}" })
		equal(registrations, 2)
		assert(previous.invalidated and previous_plain.invalidated)
		assert(not previous:matches("rootmacro") and not previous_plain:matches("rootmacro"))
		assert(find_snippet("tex", "rootmacro") ~= previous)
	end)

	test("deleted and newly created includes update the command set", function()
		vim.fn.delete(h.directory .. "/chapter.tex")
		h.reload(main, true)
		equal(definitions()["\\childmacro"], nil)
		equal(find_snippet("tex", "childmacro"), nil)
		h.write(h.directory .. "/chapter.tex", { "\\newcommand{\\replacementmacro}{replacement}" })
		h.reload(main, true)
		equal(definitions()["\\replacementmacro"], { 0, "{replacement}" })
	end)

	test("switching to a cached project cancels an outstanding scan", function()
		local slow, slow_path = h.project("slow", {
			"\\newcommand{\\slowmacro}{slow}",
			"\\input{shared}",
		}, { amssymb = true })
		plugin.scan_interval = 50
		plugin.reload_snippets(slow, true)
		assert(vim.wait(1000, function()
			return plugin.command_cache[slow_path] ~= nil
		end, 1))
		local events = h.events
		plugin.reload_snippets(main, false)
		assert(not vim.wait(100, function()
			return h.events > events
		end, 1), "Cancelled scan must not emit a completion event")
		equal(plugin.active_project_key, main_path)
		equal(plugin.project_states[slow_path], nil)
		equal(definitions()["\\slowmacro"], nil)
		assert(plugin.packages.amsmath and not plugin.packages.amssymb)
		plugin.scan_interval = 1
	end)

	test("cancelling an in-flight read closes its descriptor and discards its result", function()
		local delayed, delayed_path = h.project("delayed", { "\\newcommand{\\delayedmacro}{delayed}" })
		local traced_read = uv.fs_read
		local resume_read
		uv.fs_read = function(fd, size, offset, callback)
			if not project_fds[fd] then
				return traced_read(fd, size, offset, callback)
			end
			return traced_read(fd, size, offset, function(err, data)
				resume_read = function()
					callback(err, data)
				end
			end)
		end
		plugin.reload_snippets(delayed, true)
		assert(vim.wait(1000, function()
			return resume_read ~= nil
		end, 1))
		equal(open_files, 1)
		local events = h.events
		plugin.reload_snippets(main, false)
		uv.fs_read = traced_read
		resume_read()
		assert(vim.wait(1000, function()
			return open_files == 0
		end, 1))
		assert(not vim.wait(20, function()
			return h.events > events
		end, 1))
		equal(plugin.command_cache[delayed_path], nil)
		equal(plugin.active_project_key, main_path)
	end)

	test("failed reads close their descriptors and allow the scan to finish", function()
		local failed = h.project("failed", { "\\newcommand{\\failedmacro}{failed}" })
		local traced_read = uv.fs_read
		uv.fs_read = function(fd, size, offset, callback)
			if project_fds[fd] then
				vim.schedule(function()
					callback("EIO: simulated read failure", nil)
				end)
				return
			end
			return traced_read(fd, size, offset, callback)
		end
		h.reload(failed, true)
		uv.fs_read = traced_read
		equal(definitions(), {})
	end)

	test("VimTeX source lists are reused and duplicate paths scan only once", function()
		local known, known_path = h.project("known", { "\\newcommand{\\knownmacro}{known}", "\\input{ignored}" })
		local state = vim.b[known].vimtex
		state.__sources = { "known.tex", "shared.tex", "known.tex" }
		vim.b[known].vimtex = state
		h.reload(known, true)
		equal(definitions(), {
			["\\knownmacro"] = { 0, "{known}" },
			["\\sharedmacro"] = { 1, "{#1}" },
		})
		equal(stats[known_path], 1)
		equal(stats[h.directory .. "/ignored.tex"], nil)
	end)

	test("reconfiguring during a scan cancels it and disables dynamic snippets", function()
		local pending, pending_path = h.project("pending", {
			"\\newcommand{\\pendingmacro}{pending}",
			"\\input{shared}",
		})
		plugin.scan_interval = 50
		plugin.reload_snippets(pending, true)
		assert(vim.wait(1000, function()
			return plugin.command_cache[pending_path] ~= nil
		end, 1))
		local events = h.events
		plugin.setup({ dynamic_commands = false })
		assert(not vim.wait(100, function()
			return h.events > events
		end, 1))
		equal(plugin.new_commands, {})
		equal(find_snippet("tex", "knownmacro"), nil)
		plugin.setup({ scan_interval = 1 })
		plugin.reload_snippets(main, false)
		equal(plugin.active_project_key, main_path)
		assert(find_snippet("tex", "rootmacro"))
	end)

	test("reconfiguration discards debounce callbacks already queued on the main loop", function()
		local original_defer, original_reload = vim.defer_fn, plugin.reload_snippets
		local queued, reloads = nil, 0
		vim.defer_fn = function(fn, timeout)
			queued = fn
			return original_defer(function() end, timeout)
		end
		plugin.reload_snippets = function(...)
			reloads = reloads + 1
			return original_reload(...)
		end
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = main })
		vim.defer_fn = original_defer
		assert(queued, "Save should queue a debounced reload")
		plugin.setup({ scan_interval = 1 })
		queued()
		equal(reloads, 0)
		plugin.reload_snippets = original_reload
	end)

	print(("%d tests passed"):format(passed))
end)
