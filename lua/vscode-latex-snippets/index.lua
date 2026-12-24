local catalog = require("vscode-latex-snippets.catalog")
local uv = vim.uv or vim.loop
local Index = {}
Index.__index = Index

local function add(buckets, trigger, name, priority)
	local row = { trigger = trigger, lower = trigger:lower(), name = name, priority = priority or 1000 }
	local function put(key)
		local list = buckets[key] or {}
		if list[#list] ~= row then
			list[#list + 1] = row
			buckets[key] = list
		end
	end
	-- Match starts of words, including *equation and camelCase.
	put("")
	put(row.lower:sub(1, 1))
	for char in trigger:gmatch("%W(%w)") do
		put(char:lower())
	end
	for char in trigger:gmatch("%l(%u)") do
		put(char:lower())
	end
end

local function matches(text, query)
	local offset = 1
	for i = 1, #query do
		local pos = text:find(query:sub(i, i), offset, true)
		if not pos then
			return false
		end
		offset = pos + 1
	end
	return true
end

function Index.new(directory, read, enabled)
	return setmetatable({
		directory = directory,
		read = read,
		enabled = enabled,
		files = {},
		active = {},
		order = {},
		version = uv.hrtime(),
	}, Index)
end

-- A switched-out package can be reactivated without decoding its JSON again.
function Index:file(package)
	local path = self.directory .. "/" .. package .. ".json"
	local stat = uv.fs_stat(path)
	if not stat or stat.type ~= "file" then
		self.files[package] = nil
		return nil, "file does not exist"
	end
	local file = self.files[package]
	if file and file.size == stat.size and file.sec == stat.mtime.sec and file.nsec == stat.mtime.nsec then
		return file
	end
	local data, err = self.read(path, stat)
	if not data then
		return nil, err
	end
	file = { data = data, size = stat.size, sec = stat.mtime.sec, nsec = stat.mtime.nsec }
	self.files[package] = file
	return file
end

-- Blink uses the provider's item order to break ties. Keep LuaSnip's
-- registration order, including when a package or project is reloaded.
local function unregister(order, group)
	if group then
		for i, entry in ipairs(order) do
			if entry == group then
				table.remove(order, i)
				return
			end
		end
	end
end

function Index:activate(package)
	local file, err = self:file(package)
	if not file then
		return nil, err
	end
	if not file.buckets then
		file.package = package
		file.rank = (package == "commands" or package == "environments") and 3 or 2
		file.buckets, file.autos = {}, {}
		for name, parts in pairs(file.data) do
			if type(parts) == "table" and parts.prefix and parts.body then
				local config = parts.luasnip or {}
				if config.autotrigger then
					file.autos[name] = parts
				else
					local prefixes = type(parts.prefix) == "table" and parts.prefix or { parts.prefix }
					for _, trigger in ipairs(prefixes) do
						if type(trigger) == "string" then
							add(file.buckets, trigger, name, config.priority)
						end
					end
				end
			end
		end
	end
	unregister(self.order, self.active[package])
	self.active[package] = file
	self.order[#self.order + 1] = file
	self.version = self.version + 1
	return file.autos
end

function Index:remove(package)
	local file = self.active[package]
	unregister(self.order, file)
	self.active[package] = nil
	self.version = self.version + 1
	return file and next(file.autos) ~= nil
end

function Index:set_commands(definitions)
	unregister(self.order, self.commands)
	self.commands = { buckets = {}, rank = 1 }
	self.version = self.version + 1
	for i, definition in ipairs(definitions) do
		add(self.commands.buckets, definition.cmd:gsub("^\\", ""), i)
	end
	if #definitions > 0 then
		self.order[#self.order + 1] = self.commands
	end
end

function Index:search(query, manual, emit)
	query = query:lower()
	local key = query:sub(1, 1)
	for _, group in ipairs(self.order) do
		for _, row in ipairs(group.buckets[key] or {}) do
			if #query <= 1 or matches(row.lower, query) then
				emit(row.trigger, group.package, row.name, row.priority, group.rank)
			end
		end
	end
	if manual and query ~= "" and self.catalog then
		local remaining = 100
		catalog.search(self.catalog, query, function(row)
			if not self.active[row[2]] and self.enabled(row[2]) then
				-- Keep every exact variant even when many packages share a name.
				if remaining <= 0 and row[1]:lower() ~= query then
					return false
				end
				emit(row[1], row[2], row[3], row[4], 4)
				remaining = remaining - 1
			end
		end)
	end
end

-- Regular completions never wait for the full catalog. Concurrent manual
-- requests share the same background job, and Blink can cancel stale ones.
function Index:request_catalog(callback)
	if not self.pending then
		self.pending = {}
		catalog.start(self.directory, function(buckets)
			self.catalog = buckets
			local pending = self.pending
			self.pending = nil
			for notify in pairs(pending) do
				notify()
			end
		end)
	end
	local pending = self.pending
	pending[callback] = true
	return function()
		pending[callback] = nil
	end
end

return Index
