local h = dofile("tests/helpers.lua")
local ls, plugin = h.luasnip, h.plugin
local source = require("vscode-latex-snippets.blink").new()
local passed = 0

local function test(name, fn)
	fn()
	passed = passed + 1
	print("ok - " .. name)
end

local function context(query, manual)
	return {
		line = query,
		cursor = { 1, #query },
		bounds = { start_col = 1 },
		trigger = { kind = "keyword", initial_kind = manual and "manual" or "keyword" },
	}
end

local function query(text, manual)
	local items
	source:get_completions(context(text, manual), function(response)
		if response then
			assert(response.is_incomplete_forward and response.is_incomplete_backward)
		end
		items = response and response.items or {}
	end)
	assert(
		vim.wait(5000, function()
			return items ~= nil
		end, 1),
		"Query timed out"
	)
	return items
end

local function find(items, label, package)
	for _, item in ipairs(items) do
		if item.label == label and item.data.package == package then
			return item
		end
	end
end

local function expand(item, before, query_start)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_current_buf(buf)
	vim.bo.filetype = "tex"
	vim.bo.shiftwidth = 3
	vim.bo.expandtab = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { before })
	local ctx = {
		get_line = function()
			return before
		end,
		get_cursor = function()
			return { 1, #before }
		end,
	}
	-- A normal-mode test buffer cannot put its cursor past the last byte.
	vim.opt_local.virtualedit = "onemore"
	vim.api.nvim_win_set_cursor(0, ctx.get_cursor())
	item.textEdit = { range = { start = { line = 0, character = query_start } } }
	local completed = false
	source:execute(ctx, item, function()
		completed = true
	end)
	assert(completed)
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	if ls.session.current_nodes[buf] then
		ls.unlink_current()
	end
	return table.concat(lines, "\n")
end

h.run(function()
	local main = h.project("main", {
		"\\newcommand{\\customsum}[2]{#1 + #2}",
		"\\newcommand{\\fra}{fraction}",
	}, { amsmath = true })
	local other = h.project("other", { "\\newcommand{\\othermacro}{other}" })
	plugin.setup({ blink = true })
	h.reload(main, true)

	test("indexed completion is scoped to TeX and leaves ordinary LuaSnip lists empty", function()
		for _, ft in ipairs({ "tex", "plaintex", "lua" }) do
			vim.bo.filetype = ft
			assert(source:enabled() == (ft ~= "lua"))
			assert(#ls.get_snippets(ft) == 0)
		end
		assert(#query("") == 0)
		assert(find(query("frc"), "frac", "commands"))
		assert(not find(query("f"), "left(", "commands"))
		assert(find(query("dfr"), "dfrac", "amsmath"))
		assert(not find(query("approxeq"), "approxeq", "amssymb"))
		assert(not plugin.blink_index.catalog)
	end)

	test("priority wins over package and exact matches, and ties keep registration order", function()
		local align = query("align")
		local base = assert(find(align, "align", "environments"))
		local package = assert(find(align, "align", "amsmath"))
		assert(base.sortText < package.sortText)
		local fra = query("fra")
		assert(find(fra, "frac", "commands").sortText < find(fra, "fra").sortText)

		local packages = {}
		for _, item in ipairs(query("begin")) do
			if item.label == "begin" then
				packages[#packages + 1] = item.data.package
			end
		end
		assert(vim.deep_equal(packages, { "environments", "commands" }))
	end)

	test("resolve and expansion preserve literal docs, indentation and UTF-8 byte ranges", function()
		local entries = query("equation")
		local equation = assert(find(entries, "equation", "environments"))
		local starred = assert(find(entries, "*equation", "amsmath"))
		assert(equation.data.latex_exact and not starred.data.latex_exact)
		assert(equation.data.priority == 13000)
		local docs
		source:resolve(equation, function(result)
			docs = result
		end)
		assert(docs.detail == "\\begin{equation}\n\t$1\n\\end{equation}")
		assert(expand(equation, "eq", 0) == "\\begin{equation}\n   \n\\end{equation}")
		assert(expand(find(query("beginend"), "beginend", "commands"), "beginend", 0) == "\\begin{}\n   \n\\end{}")
		local fraction = assert(find(query("frac"), "frac", "commands"))
		assert(expand(fraction, "文字 \\frac", #"文字 \\") == "文字 \\frac{}{}")
	end)

	test("project switches retire old commands and reuse unchanged package data", function()
		local sum = assert(find(query("csum"), "customsum"))
		assert(sum.data.latex_rank == 1)
		assert(expand(sum, "csum", 0) == "\\customsum{}{}")
		local previous = plugin.blink_index.active.amsmath
		h.reload(other, true)
		assert(not find(query("customsum"), "customsum"))
		assert(not find(query("dfrac"), "dfrac", "amsmath"))
		assert(find(query("other"), "othermacro"))
		assert(expand(sum, "csum", 0) == "csum")
		plugin.reload_snippets(main)
		assert(plugin.blink_index.active.amsmath == previous)
		assert(find(query("csum"), "customsum"))
	end)

	test("explicit package selection and saves update results without changing VimTeX state", function()
		local original = vim.b[main].vimtex
		plugin.reload_snippets(main, false, { amssymb = true })
		assert(find(query("approxeq"), "approxeq", "amssymb"))
		assert(not find(query("dfrac"), "dfrac", "amsmath"))
		assert(vim.deep_equal(original, vim.b[main].vimtex))
		h.write(original.tex, { "\\newcommand{\\replacement}{updated}" })
		local events = h.events
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = main })
		assert(vim.wait(3000, function()
			return h.events > events
		end, 1))
		assert(find(query("replacement"), "replacement"))
		assert(not find(query("csum"), "customsum"))
		assert(find(query("dfrac"), "dfrac", "amsmath"))
	end)

	local dir = h.directory .. "/snippets"
	vim.fn.mkdir(dir)
	local function write(name, data)
		h.write(dir .. "/" .. name .. ".json", { vim.json.encode(data) })
	end
	local variants = {}
	for i = 1, 120 do
		variants["choice" .. i] = { prefix = "similar" .. i, body = "choice" }
	end
	variants.single = { prefix = "x", body = "short" }
	write("variants", variants)
	write("commands", {})
	write("environments", {})
	write("extra", { sample = { prefix = { "fooBar", "foobar" }, body = "first", description = "Example" } })
	write("excluded", { blocked = { prefix = "fooBlocked", body = "blocked" } })
	write("class-custom", { class = { prefix = "fooClass", body = "class" } })
	write("amsmath", {
		active = { prefix = "fooActive", body = "active" },
		auto = { prefix = "fooAuto", body = "auto", luasnip = { autotrigger = true } },
	})
	local function reset()
		plugin.setup({ blink = true, pkgs_excluded = { "^excluded$" } })
		plugin.reload_snippets(main)
	end
	plugin.snippets_dir = dir
	-- Keep this fixture's on-disk catalog out of the user's normal cache.
	vim.env.XDG_CACHE_HOME = h.directory
	reset()

	test("manual search respects filters, aliases, cancellation and active package boundaries", function()
		local cancelled = false
		local cancel = source:get_completions(context("foo", true), function()
			cancelled = true
		end)
		cancel()
		local items = query("foo", true)
		assert(not cancelled)
		assert(#items == 4, vim.inspect(items))
		assert(find(items, "fooClass", "class-custom"))
		assert(find(items, "fooActive", "amsmath").data.latex_rank == 2)
		assert(#ls.get_snippets("tex", { type = "autosnippets" }) == 1)
		assert(not plugin.blink_index.files.extra)
		local item = assert(find(items, "fooBar", "extra"))
		assert(item.data.latex_rank == 4)
		assert(expand(item, "foo", 0) == "first")
		assert(not plugin.packages.extra)
		assert(not find(query("foo"), "fooBar", "extra"))
		assert(#ls.get_snippets("tex") == 0)
	end)

	test("manual prefixes are bounded and narrower queries can retrieve later results", function()
		assert(#query("sim", true) == 100)
		assert(find(query("similar99", true), "similar99", "variants"))
		assert(find(query("x", true), "x", "variants"))
		assert(not find(query("x"), "x", "variants"))
	end)

	test("catalog refresh handles changed, added and deleted JSON files", function()
		reset()
		assert(find(query("foo", true), "fooBar", "extra"))
		write("extra", { changed = { prefix = "fooChanged", body = "updated body" } })
		write("added", { new = { prefix = "foonew", body = "new" } })
		vim.fn.delete(dir .. "/class-custom.json")
		reset()
		local items = query("foo", true)
		assert(#items == 3, vim.inspect(items))
		assert(find(items, "fooChanged", "extra"))
		assert(find(items, "foonew", "added"))
		assert(not find(items, "fooClass", "class-custom"))
	end)

	test("returning to the LuaSnip loader restores registrations without duplicates", function()
		plugin.setup({})
		plugin.reload_snippets(main)
		assert(not source:enabled())
		local count = 0
		for _, snippet in ipairs(ls.get_snippets("tex")) do
			if snippet.trigger == "fooActive" and not snippet.invalidated then
				count = count + 1
			end
		end
		assert(count == 1)
	end)
	print(("%d Blink tests passed"):format(passed))
end)
