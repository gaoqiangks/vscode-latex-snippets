local M = {}

local uv = vim.uv or vim.loop
local luasnip = require("luasnip")
local insert_node = luasnip.insert_node
local text_node = luasnip.text_node
local snippet_proxy = require("luasnip.nodes.snippetProxy")
local snippet_source = luasnip.snippet_source
local events = require("luasnip.util.events")

M.packages = {}
M.base_snippets = {}
M.command_cache = {}
M.project_states = {}
M.scan_generation = 0

local query_sources = {
	[[
    (new_command_definition
      declaration: (curly_group_command_name
        command: (command_name) @cmdname)
      .
      implementation: (curly_group) @implementation)
    ]],
	[[
    (new_command_definition
      declaration: (curly_group_command_name
        command: (command_name) @cmdname)
      argc: (brack_group_argc
        value: (argc) @argc)
      implementation: (curly_group) @implementation)
    ]],
}

local command_queries

local function get_command_queries()
	if command_queries then
		return command_queries
	end

	command_queries = {}
	for i, source in ipairs(query_sources) do
		local ok, query = pcall(vim.treesitter.query.parse, "latex", source)
		if not ok then
			command_queries = {}
			vim.notify_once(
				"vscode-latex-snippets: Tree-sitter LaTeX parser unavailable; dynamic command scanning is disabled",
				vim.log.levels.WARN
			)
			break
		end
		local captures = {}
		for id, name in ipairs(query.captures) do
			captures[name] = id
		end
		command_queries[i] = { query = query, captures = captures }
	end
	return command_queries
end

local function read_file(path, size)
	local fd = uv.fs_open(path, "r", 438)
	if not fd then
		return nil
	end
	local data = uv.fs_read(fd, size, 0)
	uv.fs_close(fd)
	return data
end

local function read_file_async(path, size, callback)
	local finish = vim.schedule_wrap(callback)
	uv.fs_open(path, "r", 438, function(_, fd)
		if not fd then
			finish(nil)
			return
		end
		uv.fs_read(fd, size, 0, function(_, data)
			-- Always close the descriptor, including when a scan was cancelled.
			uv.fs_close(fd, function()
				finish(data)
			end)
		end)
	end)
end

local function first_node(value)
	if type(value) == "table" then
		return value[1]
	end
	return value
end

local function strip_comments(source)
	local output = {}
	for original in (source .. "\n"):gmatch("(.-)\n") do
		local line = original
		local start = 1
		while true do
			local index = line:find("%", start, true)
			if not index then
				break
			end
			local escapes = 0
			local cursor = index - 1
			while cursor > 0 and line:sub(cursor, cursor) == "\\" do
				escapes = escapes + 1
				cursor = cursor - 1
			end
			if escapes % 2 == 0 then
				line = line:sub(1, index - 1)
				break
			end
			start = index + 1
		end
		output[#output + 1] = line
	end
	return table.concat(output, "\n")
end

local function get_includes(source)
	source = strip_comments(source)
	local includes = {}
	for _, command in ipairs({ "input", "include", "subfile" }) do
		for path in source:gmatch("\\" .. command .. "%s*{%s*([^}]-)%s*}") do
			includes[#includes + 1] = { path = path }
		end
	end
	for _, command in ipairs({ "import", "subimport", "inputfrom", "subinputfrom", "includefrom", "subincludefrom" }) do
		local pattern = "\\" .. command .. "%s*{%s*([^}]-)%s*}%s*{%s*([^}]-)%s*}"
		for directory, path in source:gmatch(pattern) do
			includes[#includes + 1] = { directory = directory, path = path }
		end
	end
	return includes
end

local function parse_commands(source)
	local ok, parser = pcall(vim.treesitter.get_string_parser, source, "latex")
	if not ok then
		return {}
	end
	local trees = parser:parse()
	if not trees or not trees[1] then
		return {}
	end

	local commands = {}
	local seen = {}
	local root = trees[1]:root()
	for _, entry in ipairs(get_command_queries()) do
		local query, captures = entry.query, entry.captures
		for _, match in query:iter_matches(root, source, 0, -1) do
			local cmd_node = first_node(match[captures.cmdname])
			local implementation_node = first_node(match[captures.implementation])
			if cmd_node and implementation_node then
				local cmd = vim.treesitter.get_node_text(cmd_node, source)
				local argc_node = captures.argc and first_node(match[captures.argc])
				local argc = argc_node and tonumber(vim.treesitter.get_node_text(argc_node, source)) or nil
				local key = cmd .. ":" .. tostring(argc or 0)
				if not seen[key] then
					seen[key] = true
					commands[#commands + 1] = {
						cmd = cmd,
						argc = argc,
						implementation = vim.treesitter.get_node_text(implementation_node, source),
					}
				end
			end
		end
	end

	return commands
end

local function get_newcommands(path, stat, generation, schedule_parse, callback)
	if not stat or stat.type ~= "file" then
		M.command_cache[path] = nil
		callback({}, {})
		return
	end

	local stamp = table.concat({ stat.size, stat.mtime.sec, stat.mtime.nsec }, ":")
	local cached = M.command_cache[path]
	if cached and cached.stamp == stamp then
		callback(cached.commands, cached.includes)
		return
	end

	read_file_async(path, stat.size, function(source)
		if generation ~= M.scan_generation then
			return
		end
		if not source then
			callback({}, {})
			return
		end
		schedule_parse(function()
			local commands = parse_commands(source)
			local includes = get_includes(source)
			M.command_cache[path] = { stamp = stamp, commands = commands, includes = includes }
			callback(commands, includes)
		end)
	end)
end

local function get_snippets_dir()
	local source = debug.getinfo(1, "S").source:gsub("^@", "")
	return vim.fs.dirname(vim.fs.dirname(source)) .. "/snippets"
end

M.snippets_dir = get_snippets_dir()

local snippet_filetypes = { "tex", "plaintex" }

local function snippet_key(name, filetype)
	return "vscode_latex_snippets_" .. name .. "_" .. filetype
end

local function read_snippet_data(path)
	local stat = uv.fs_stat(path)
	if not stat or stat.type ~= "file" then
		return nil, "file does not exist"
	end

	local contents = read_file(path, stat.size)
	if not contents then
		return nil, "file could not be read"
	end

	local ok, data = pcall(vim.json.decode, contents)
	if not ok or type(data) ~= "table" then
		return nil, ok and "top-level value is not an object" or data
	end

	return data
end

local relative_indent_opts = {
	callbacks = {
		[-1] = {
			[events.pre_expand] = function()
				return { env_override = { VLS_INDENT = string.rep(" ", vim.fn.shiftwidth()) } }
			end,
		},
	},
}

local function environment_body(body)
	if type(body) ~= "string" or not body:find("\n\t", 1, true) then
		return body
	end
	local env = body:match("^\\begin(%b{})")
	local closing = env and body:find("\n\\end" .. env, 1, true)
	if not closing then
		return body
	end
	-- Keep inline tabs and anything following the environment literal.
	local contents = body:sub(1, closing - 1):gsub("\n(\t+)", function(tabs)
		return "\n" .. string.rep("${VLS_INDENT}", #tabs)
	end)
	return contents .. body:sub(closing), relative_indent_opts
end

local function parse_snippet_data(data, path)
	local snippets = {}
	for name, parts in pairs(data) do
		if type(parts) == "table" and parts.prefix and parts.body then
			local prefixes = type(parts.prefix) == "table" and parts.prefix or { parts.prefix }
			local body = type(parts.body) == "table" and table.concat(parts.body, "\n") or parts.body
			local expansion_body, opts = environment_body(body)
			local config = parts.luasnip or {}
			for _, prefix in ipairs(prefixes) do
				if type(prefix) == "string" and type(body) == "string" then
					local parsed_ok, snippet = pcall(snippet_proxy, {
						trig = prefix,
						name = name,
						desc = parts.description or name,
						wordTrig = config.wordTrig,
						priority = config.priority,
						snippetType = config.autotrigger and "autosnippet" or "snippet",
					}, expansion_body, opts)
					if not parsed_ok then
						return nil, ("snippet %s could not be parsed: %s"):format(name, snippet)
					end
					snippet.docstring = body
					snippet._source = snippet_source.from_location(path)
					snippets[#snippets + 1] = snippet
				end
			end
		end
	end
	return snippets
end

local function unload_snippet_file(name)
	for _, filetype in ipairs(snippet_filetypes) do
		luasnip.add_snippets(filetype, {}, {
			type = "snippets",
			key = snippet_key(name, filetype),
		})
	end
end

local function load_snippet_file(name)
	local path = M.snippets_dir .. "/" .. name .. ".json"
	local data, err = read_snippet_data(path)
	if not data then
		unload_snippet_file(name)
		return false, err
	end
	-- Snippet objects cannot be shared by two filetypes because LuaSnip assigns
	-- each object an id while adding it. Parse once per target filetype instead.
	for _, filetype in ipairs(snippet_filetypes) do
		local snippets, parse_err = parse_snippet_data(data, path)
		if not snippets then
			unload_snippet_file(name)
			return false, parse_err
		end
		luasnip.add_snippets(filetype, snippets, {
			type = "snippets",
			key = snippet_key(name, filetype),
		})
	end
	return true
end

local function load_base_snippets()
	for _, name in ipairs({ "environments", "commands" }) do
		if not M.base_snippets[name] then
			local ok, err = load_snippet_file(name)
			if ok then
				M.base_snippets[name] = true
			else
				vim.notify(("Failed to load %s snippets: %s"):format(name, err), vim.log.levels.WARN)
			end
		end
	end
end

local function matches_any(name, patterns)
	for _, pattern in ipairs(patterns) do
		if name:match(pattern) then
			return true
		end
	end
	return false
end

local function load_package_snippets(vimtex)
	local packages = vim.tbl_keys(vimtex.packages or {})
	if vimtex.documentclass and vimtex.documentclass ~= "" then
		packages[#packages + 1] = "class-" .. vimtex.documentclass
	end

	local wanted = {}
	for _, package in ipairs(packages) do
		local enabled = not matches_any(package, M.pkgs_excluded)
			and (#M.pkgs_included == 0 or matches_any(package, M.pkgs_included))
		if enabled then
			wanted[package] = true
		end
	end

	local unloaded = false
	for package in pairs(M.packages) do
		if not wanted[package] then
			unload_snippet_file(package)
			M.packages[package] = nil
			unloaded = true
		end
	end
	if unloaded then
		luasnip.clean_invalidated({ inv_limit = 0 })
	end

	for package in pairs(wanted) do
		if not M.packages[package] then
			local ok, err = load_snippet_file(package)
			if ok then
				M.packages[package] = true
			elseif err ~= "file does not exist" then
				vim.notify(("Failed to load package %s snippets: %s"):format(package, err), vim.log.levels.WARN)
			end
		end
	end
end

local function same_definitions(left, right)
	if left == right then
		return true
	end
	if not left or #left ~= #right then
		return false
	end
	for i, definition in ipairs(left) do
		local other = right[i]
		if
			definition.cmd ~= other.cmd
			or definition.argc ~= other.argc
			or definition.implementation ~= other.implementation
		then
			return false
		end
	end
	return true
end

local function dynamic_snippet(definition)
	local trigger = definition.cmd:gsub("^\\", "")
	if trigger == "" then
		return nil
	end
	local body = { "\\" .. trigger }
	for i = 1, definition.argc or 0 do
		body[#body + 1] = "{${" .. i .. "}}"
	end
	body[#body + 1] = "$0"
	return snippet_proxy({ trig = trigger, desc = definition.implementation }, table.concat(body), {
		-- Construct nodes only on expansion; no LSP parsing or escaping needed.
		parse_fn = function()
			local nodes = { text_node("\\" .. trigger) }
			for i = 1, definition.argc or 0 do
				nodes[#nodes + 1] = text_node("{")
				nodes[#nodes + 1] = insert_node(i)
				nodes[#nodes + 1] = text_node("}")
			end
			nodes[#nodes + 1] = insert_node(0)
			return nodes
		end,
	})
end

local function generate_latex_cmds(definitions)
	local unchanged = same_definitions(M.new_commands, definitions)
	M.new_commands = definitions
	if unchanged then
		return
	end
	for _, filetype in ipairs(snippet_filetypes) do
		local snippets = {}
		for _, definition in ipairs(definitions) do
			snippets[#snippets + 1] = dynamic_snippet(definition)
		end
		-- Each filetype needs independent objects: LuaSnip mutates their ids.
		luasnip.add_snippets(filetype, snippets, {
			type = "snippets",
			key = "dynamic_latex_defs_" .. filetype,
		})
	end
end

local function get_project(bufnr)
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return nil
	end
	local vimtex = vim.b[bufnr].vimtex
	if type(vimtex) ~= "table" or not vimtex.tex then
		return nil
	end

	local state
	local id = vim.b[bufnr].vimtex_id
	if type(id) == "number" then
		local ok, state_module = pcall(require, "vimtex.state")
		if ok then
			state = state_module.get(id)
		end
	end
	state = state or vimtex

	local root = state.root or vim.fs.dirname(state.tex)
	local files = { vim.fs.normalize(state.tex) }
	local discover_sources = true
	-- Reuse VimTeX's list only when another feature has already populated it.
	-- Calling get_sources() here would synchronously parse the whole project.
	if type(state.__sources) == "table" then
		files = {}
		discover_sources = false
		for _, source in ipairs(state.__sources) do
			files[#files + 1] = vim.fs.normalize(vim.fs.joinpath(root, source))
		end
	end

	return {
		key = vim.fs.normalize(state.tex),
		files = files,
		root = root,
		discover_sources = discover_sources,
		vimtex = vimtex,
	}
end

local function scan_project(project, generation)
	local definitions = {}
	local seen_definitions = {}
	local seen_files = {}
	local queued_files = {}
	for _, path in ipairs(project.files) do
		queued_files[path] = true
	end
	local index = 1
	local stats = {}
	local next_parse_at = 0

	local function schedule_parse(parse)
		local function run()
			if generation ~= M.scan_generation then
				return
			end
			parse()
			uv.update_time()
			next_parse_at = uv.now() + M.scan_interval
		end
		-- File I/O already yields to the event loop. Count that time toward
		-- the parsing interval instead of adding a timer delay to every read.
		local delay = next_parse_at - uv.now()
		if delay > 0 then
			vim.defer_fn(run, delay)
		else
			run()
		end
	end

	local function stat_file(path, callback)
		local finish = vim.schedule_wrap(function(stat)
			if generation == M.scan_generation then
				if not stat then
					M.command_cache[path] = nil
				end
				callback(stat)
			end
		end)
		if stats[path] ~= nil then
			finish(stats[path] or nil)
			return
		end
		uv.fs_stat(path, function(_, stat)
			stats[path] = stat or false
			finish(stat)
		end)
	end

	local function enqueue_include(parent, include, done)
		local path = include.path
		if not path:match("%.[%w]+$") then
			path = path .. ".tex"
		end

		local base = vim.fs.dirname(parent)
		if include.directory and include.directory ~= "" then
			base = vim.fs.joinpath(base, include.directory)
		end
		local candidate = vim.fs.normalize(vim.fs.joinpath(base, path))
		local function enqueue(resolved, stat)
			if stat and stat.type == "file" and not queued_files[resolved] then
				queued_files[resolved] = true
				project.files[#project.files + 1] = resolved
			end
			done()
		end
		stat_file(candidate, function(stat)
			if stat then
				enqueue(candidate, stat)
				return
			end
			local fallback = vim.fs.normalize(vim.fs.joinpath(project.root, include.directory or "", path))
			stat_file(fallback, function(fallback_stat)
				enqueue(fallback, fallback_stat)
			end)
		end)
	end

	local function enqueue_includes(parent, includes, done)
		local include_index = 1
		local function next_include()
			-- Skip unsupported includes iteratively to avoid deep recursion.
			while project.discover_sources and include_index <= #includes do
				local include = includes[include_index]
				include_index = include_index + 1
				if include.path ~= "" and not include.path:find("\\", 1, true) then
					enqueue_include(parent, include, next_include)
					return
				end
			end
			done()
		end
		next_include()
	end

	local function scan_next()
		if generation ~= M.scan_generation then
			return
		end

		while index <= #project.files do
			local path = project.files[index]
			index = index + 1
			if not seen_files[path] then
				seen_files[path] = true
				stat_file(path, function(stat)
					get_newcommands(path, stat, generation, schedule_parse, function(commands, includes)
						for _, command in ipairs(commands) do
							local key = command.cmd .. ":" .. tostring(command.argc or 0)
							if not seen_definitions[key] then
								seen_definitions[key] = true
								definitions[#definitions + 1] = command
							end
						end
						enqueue_includes(path, includes, function()
							vim.schedule(scan_next)
						end)
					end)
				end)
				return
			end
		end

		M.project_states[project.key] = definitions
		generate_latex_cmds(definitions)
		M.active_project_key = project.key
		M.scanning_project_key = nil
		vim.api.nvim_exec_autocmds("User", {
			pattern = "VscodeLatexSnippetsReloaded",
			modeline = false,
			data = { project = project.key, files = #project.files },
		})
	end

	scan_next()
end

function M.reload_snippets(bufnr, force)
	bufnr = bufnr or vim.api.nvim_get_current_buf()
	load_base_snippets()
	local project = get_project(bufnr)
	if not project then
		return
	end

	load_package_snippets(project.vimtex)
	if not M.dynamic_commands then
		return
	end
	-- Cancel before the cached-project fast path, so an older scan cannot
	-- publish its snippets after switching back to an already loaded project.
	if M.scanning_project_key and M.scanning_project_key ~= project.key then
		M.scan_generation = M.scan_generation + 1
		M.scanning_project_key = nil
	end
	if M.project_states[project.key] and not force then
		if M.active_project_key ~= project.key then
			generate_latex_cmds(M.project_states[project.key])
			M.active_project_key = project.key
		end
		return
	end
	if M.scanning_project_key == project.key and not force then
		return
	end

	M.scan_generation = M.scan_generation + 1
	M.scanning_project_key = project.key
	scan_project(project, M.scan_generation)
end

local timer
local pending_bufnr
local pending_force = false
local reload_generation = 0

local function cancel_reload()
	reload_generation = reload_generation + 1
	if timer then
		if not timer:is_closing() then
			timer:stop()
			timer:close()
		end
		timer = nil
	end
end

local function reload_debounced(bufnr, force)
	pending_bufnr = bufnr
	pending_force = pending_force or force
	cancel_reload()
	local generation = reload_generation
	timer = vim.defer_fn(function()
		if generation ~= reload_generation then
			return
		end
		timer = nil
		local target, do_force = pending_bufnr, pending_force
		pending_bufnr, pending_force = nil, false
		M.reload_snippets(target, do_force)
	end, M.debounce)
end

function M.setup(opts)
	opts = opts or {}
	M.scan_generation = M.scan_generation + 1
	M.scanning_project_key = nil
	cancel_reload()
	pending_bufnr, pending_force = nil, false
	M.pkgs_included = opts.pkgs_included or {}
	M.pkgs_excluded = opts.pkgs_excluded or {}
	M.dynamic_commands = opts.dynamic_commands ~= false
	M.debounce = opts.debounce or 100
	M.scan_interval = opts.scan_interval or 1
	if not M.dynamic_commands and M.new_commands then
		generate_latex_cmds({})
		M.active_project_key = nil
	end
	load_base_snippets()

	local group = vim.api.nvim_create_augroup("VscodeLatexSnippets", { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = "VimtexEventInitPost",
		callback = function(args)
			reload_debounced(args.buf, false)
		end,
	})
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = group,
		pattern = "*.tex",
		callback = function(args)
			local path = vim.api.nvim_buf_get_name(args.buf)
			M.command_cache[path] = nil
			local vimtex = vim.b[args.buf].vimtex
			if vimtex and vimtex.tex then
				M.project_states[vim.fs.normalize(vimtex.tex)] = nil
			end
			reload_debounced(args.buf, true)
		end,
	})
	vim.api.nvim_create_autocmd("BufEnter", {
		group = group,
		pattern = "*.tex",
		callback = function(args)
			reload_debounced(args.buf, false)
		end,
	})
end

return M
