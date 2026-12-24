local h = dofile("tests/helpers.lua")
local uv = vim.uv or vim.loop
local luasnip = h.luasnip

local packages = {
	amsmath = true,
	amssymb = true,
	amsthm = true,
	mathtools = true,
	tikz = true,
	graphicx = true,
	hyperref = true,
	xcolor = true,
	booktabs = true,
	geometry = true,
	biblatex = true,
	["unicode-math"] = true,
	cleveref = true,
	tcolorbox = true,
	siunitx = true,
	enumitem = true,
}

local all_packages = vim.env.VLS_ALL == "1"
if all_packages then
	for name in vim.fs.dir(h.plugin.snippets_dir) do
		local package = name:match("^(.*)%.json$")
		if package and package ~= "commands" and package ~= "environments" then
			packages[package] = true
		end
	end
end

local function elapsed(start)
	return (uv.hrtime() - start) / 1e6
end

local function match_time(trigger, expected)
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { trigger .. " " })
	vim.api.nvim_win_set_cursor(0, { 1, #trigger })
	local times = {}
	for i = 1, 21 do
		local start = uv.hrtime()
		local matched = luasnip.expandable()
		times[i] = elapsed(start)
		assert(matched == expected, "Unexpected match for " .. trigger)
	end
	table.sort(times)
	return times[11]
end

local function expand(snippet)
	local start = uv.hrtime()
	luasnip.snip_expand(snippet)
	local ms = elapsed(start)
	luasnip.unlink_current()
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { "" })
	vim.api.nvim_win_set_cursor(0, { 1, 0 })
	return ms
end

local function benchmark_expansion(ft)
	local snippets = vim.tbl_filter(function(s)
		local source = luasnip.snippet_source.get(s)
		return source and packages[source.file:match("([^/]+)%.json$")]
	end, luasnip.get_snippets(ft))
	-- Use a stable order so repeat measurements cover the same sample.
	table.sort(snippets, function(a, b)
		if a.trigger ~= b.trigger then
			return a.trigger < b.trigger
		end
		if a.name ~= b.name then
			return a.name < b.name
		end
		return a._source.file < b._source.file
	end)
	local first, total = {}, 0
	for i, snippet in ipairs(snippets) do
		first[i] = expand(snippet)
		total = total + first[i]
	end
	local repeated = {}
	for i = 1, math.min(#snippets, 500) do
		repeated[i] = expand(snippets[i])
	end
	table.sort(first)
	table.sort(repeated)
	return {
		count = #snippets,
		first_total_ms = total,
		first_median_ms = first[math.ceil(#first / 2)],
		repeat_median_ms = repeated[math.ceil(#repeated / 2)],
	}
end

h.run(function()
	local project = h.project("packages", {}, packages)
	vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
	vim.bo.undolevels = -1
	vim.bo.filetype = "tex"
	-- Warm up LuaSnip's expansion code without touching any package snippets.
	expand(luasnip.snippet("warmup", { luasnip.text_node("warmup") }))
	collectgarbage("collect")
	local before = collectgarbage("count")
	local rss = uv.resident_set_memory()
	local start = uv.hrtime()
	h.plugin.setup({ dynamic_commands = false })
	local result = { setup_ms = elapsed(start) }
	start = uv.hrtime()
	h.plugin.reload_snippets(project, false)
	result.packages_ms = elapsed(start)
	assert(vim.deep_equal(h.plugin.packages, packages), "Missing benchmark package")
	collectgarbage("collect")
	result.load_heap_mib = (collectgarbage("count") - before) / 1024
	result.load_rss_mib = (uv.resident_set_memory() - rss) / 2 ^ 20
	result.package_files = vim.tbl_count(packages)
	result.tex_count = #luasnip.get_snippets("tex")
	result.plaintex_count = #luasnip.get_snippets("plaintex")
	result.miss_ms = match_time("vlsnomatchingtriggerzzz", false)
	result.hit_ms = match_time("equation", true)
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { "" })
	if all_packages then
		print(vim.json.encode(result))
		return
	end
	result.tex = benchmark_expansion("tex")
	result.plaintex = benchmark_expansion("plaintex")
	assert(result.tex.count > 0 and result.tex.count == result.plaintex.count)
	result.load_and_expand_ms = result.packages_ms + result.tex.first_total_ms + result.plaintex.first_total_ms
	print(vim.json.encode(result))
end)
