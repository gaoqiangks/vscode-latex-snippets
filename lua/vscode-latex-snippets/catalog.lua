-- The catalog contains only search keys. Descriptions and bodies stay in the
-- original package files until a result is selected for preview or expansion.
local M = {}
local uv = vim.uv or vim.loop

-- Runs in a libuv worker. It must be self-contained (no module upvalues).
local function compile(directory, cache_path)
	local uv = vim.uv or vim.loop
	local function read(path, decode)
		local file = io.open(path, "rb")
		if not file then
			return
		end
		local contents = file:read("*a")
		file:close()
		local ok, data = pcall(decode, contents)
		if ok and type(data) == "table" then
			return data
		end
	end

	local function build()
		local cache = read(cache_path, vim.mpack.decode) or {}
		local stamps, buckets = cache.stamps or {}, cache.buckets or {}
		local scan = assert(uv.fs_scandir(directory))
		local current, changed = {}, {}
		while true do
			local filename = uv.fs_scandir_next(scan)
			if not filename then
				break
			end
			local package = filename:match("^(.*)%.json$")
			if package and package ~= "commands" and package ~= "environments" then
				local stat = uv.fs_stat(directory .. "/" .. filename)
				if stat and stat.type == "file" then
					local stamp = table.concat({ stat.size, stat.mtime.sec, stat.mtime.nsec }, ":")
					current[package] = stamp
					if stamps[package] ~= stamp then
						changed[package] = true
					end
				end
			end
		end
		for package in pairs(stamps) do
			if not current[package] then
				changed[package] = true
			end
		end
		if not next(changed) then
			return vim.mpack.encode(buckets)
		end

		-- Keep unchanged entries even when packages are added or removed.
		local groups = {}
		for key, packed in pairs(buckets) do
			local group = {}
			for _, row in ipairs(vim.mpack.decode(packed)) do
				if not changed[row[2]] then
					group[#group + 1] = row
				end
			end
			groups[key] = group
		end
		for package in pairs(changed) do
			if current[package] then
				local data = read(directory .. "/" .. package .. ".json", vim.json.decode)
				if not data then
					current[package] = nil -- retry a failed read next time
				end
				for name, parts in pairs(data or {}) do
					if type(parts) == "table" and parts.prefix and parts.body then
						local opts = parts.luasnip or {}
						local prefixes = type(parts.prefix) == "table" and parts.prefix or { parts.prefix }
						for _, trigger in ipairs(prefixes) do
							if type(trigger) == "string" and not opts.autotrigger then
								local key = trigger:sub(1, 2):lower()
								local group = groups[key] or {}
								group[#group + 1] = { trigger, package, name, opts.priority or 1000 }
								groups[key] = group
							end
						end
					end
				end
			end
		end
		for key, group in pairs(groups) do
			table.sort(group, function(a, b)
				local left, right = a[1]:lower(), b[1]:lower()
				if left ~= right then
					return left < right
				end
				if a[4] ~= b[4] then
					return a[4] > b[4]
				end
				if a[2] ~= b[2] then
					return a[2] < b[2]
				end
				return a[3] < b[3]
			end)
			buckets[key] = #group > 0 and vim.mpack.encode(group) or nil
		end

		-- Atomic replacement also allows two Neovim processes to warm the cache.
		local tmp = cache_path .. "." .. uv.os_getpid() .. "." .. uv.hrtime()
		local file = io.open(tmp, "wb")
		if file then
			local written = file:write(vim.mpack.encode({ stamps = current, buckets = buckets }))
			local closed = file:close()
			if not written or not closed or not os.rename(tmp, cache_path) then
				os.remove(tmp)
			end
		end
		return vim.mpack.encode(buckets)
	end
	local ok, result = pcall(build)
	collectgarbage("collect")
	return ok, result
end

function M.start(directory, done)
	local folder = vim.fn.stdpath("cache") .. "/vscode-latex-snippets"
	pcall(vim.fn.mkdir, folder, "p")
	local path = folder .. "/v1-" .. vim.fn.sha256(directory) .. ".mpack"
	local work = uv.new_work(
		compile,
		vim.schedule_wrap(function(ok, result)
			if not ok then
				vim.notify("LaTeX snippet index: " .. tostring(result), vim.log.levels.WARN)
			end
			done(ok and vim.mpack.decode(result) or {})
		end)
	)
	work:queue(directory, path)
end

-- Decode just the requested prefix. The sorted range starts at a lower bound,
-- so a long, uncommon query never walks all entries sharing two letters.
function M.search(buckets, query, accept)
	local key = query:sub(1, 2)
	local rows = buckets[key]
	if type(rows) == "string" then
		rows = vim.mpack.decode(rows)
		buckets[key] = rows
	end
	if not rows then
		return
	end
	local lo, hi = 1, #rows + 1
	while lo < hi do
		local mid = math.floor((lo + hi) / 2)
		if rows[mid][1]:lower() < query then
			lo = mid + 1
		else
			hi = mid
		end
	end
	for i = lo, #rows do
		local row = rows[i]
		if row[1]:sub(1, #query):lower() ~= query or accept(row) == false then
			break
		end
	end
end

return M
