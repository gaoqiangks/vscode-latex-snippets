local h = dofile("tests/helpers.lua")
local uv = vim.uv or vim.loop
local source = require("vscode-latex-snippets.blink").new()
local packages = dofile("tests/packages.lua")

local function elapsed(start)
	return (uv.hrtime() - start) / 1e6
end

local function benchmark(query, manual)
	local ctx = {
		line = query,
		bounds = { start_col = 1 },
		cursor = { 1, #query },
		trigger = { kind = manual and "manual" or "keyword" },
	}
	local count
	local function request()
		local start = uv.hrtime()
		count = nil
		source:get_completions(ctx, function(result)
			count = #result.items
		end)
		if not count then
			assert(
				vim.wait(30000, function()
					return count ~= nil
				end, 1),
				"Catalog request timed out"
			)
		end
		return elapsed(start)
	end
	local first = request()
	local times = {}
	for i = 1, 51 do
		times[i] = request()
	end
	table.sort(times)
	return { first_ms = first, median_ms = times[26], p95_ms = times[49], count = count }
end

h.run(function()
	local project = h.project("bench", {}, packages)
	vim.bo.filetype = "tex"
	collectgarbage("collect")
	local before = collectgarbage("count")
	local start = uv.hrtime()
	h.plugin.setup({ blink = true, dynamic_commands = false })
	local result = { setup_ms = elapsed(start) }
	start = uv.hrtime()
	h.plugin.reload_snippets(project)
	result.packages_ms = elapsed(start)
	assert(vim.deep_equal(h.plugin.packages, packages))
	collectgarbage("collect")
	result.load_heap_mib = (collectgarbage("count") - before) / 1024
	result.project = benchmark("frac", false)
	result.initial = benchmark("f", false)
	result.fuzzy = benchmark("frc", false)
	assert(not h.plugin.blink_index.catalog)
	result.manual = benchmark("frac", true)
	result.manual_math = benchmark("math", true)
	assert(result.manual.count > result.project.count and result.project.count > 0)
	collectgarbage("collect")
	result.catalog_heap_mib = (collectgarbage("count") - before) / 1024
	assert(#h.luasnip.get_snippets("tex") == 0, "Unexpected LuaSnip registrations")
	print(vim.json.encode(result))
end)
