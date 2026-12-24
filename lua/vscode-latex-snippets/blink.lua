local plugin = require("vscode-latex-snippets")
local Source = {}
Source.__index = Source

function Source.new()
	return setmetatable({}, Source)
end

function Source:enabled()
	local ft = vim.bo.filetype
	return plugin.blink_index ~= nil and (ft == "tex" or ft == "plaintex")
end

function Source:get_completions(ctx, callback)
	local index = plugin.blink_index
	local query = ctx.line:sub(ctx.bounds.start_col, ctx.cursor[2])
	local manual = ctx.trigger.initial_kind == "manual" or ctx.trigger.kind == "manual"
	if not index or (query == "" and not manual) then
		return callback()
	end

	local function complete()
		if plugin.blink_index ~= index then
			return callback()
		end
		local items = {}
		local before = ctx.line:sub(1, ctx.cursor[2])
		index:search(query, manual, function(trigger, package, name, priority, rank)
			local exact = trigger == query or (#trigger > #query and before:sub(-#trigger) == trigger)
			items[#items + 1] = {
				label = trigger,
				kind = vim.lsp.protocol.CompletionItemKind.Snippet,
				insertText = trigger,
				insertTextFormat = vim.lsp.protocol.InsertTextFormat.PlainText,
				sortText = ("%d%d%08d%s"):format(exact and 0 or 1, rank, 1000000 - priority, trigger),
				data = {
					trigger = trigger,
					package = package,
					name = name,
					priority = priority,
					latex_rank = rank,
					latex_exact = exact,
					version = index.version,
				},
			}
		end)
		callback({ items = items, is_incomplete_forward = true, is_incomplete_backward = true })
	end
	if manual and query ~= "" and not index.catalog then
		return index:request_catalog(complete)
	end
	complete()
end

function Source:resolve(item, callback)
	local body, description = plugin.blink_entry(item.data)
	if not body then
		return callback(item)
	end
	local resolved = vim.tbl_extend("force", item, { detail = body })
	resolved.documentation = {
		kind = "markdown",
		value = type(description) == "table" and table.concat(description, "\n") or description,
	}
	callback(resolved)
end

function Source:execute(ctx, item, callback)
	local snippet = plugin.blink_entry(item.data, true)
	if not snippet then
		return callback()
	end
	-- Blink provides the final UTF-8 edit range on acceptance. Keep a typed
	-- backslash only if the body does not already provide one.
	local cursor = ctx.get_cursor()
	local before = ctx.get_line():sub(1, cursor[2])
	local start = item.textEdit.range.start.character
	local params = snippet:matches(before)
	if params and params.trigger then
		start = cursor[2] - #params.trigger
	end
	if start > 0 and before:sub(start, start) == "\\" and snippet.docstring:sub(1, 1) == "\\" then
		start = start - 1
	end
	require("luasnip").snip_expand(snippet, {
		expand_params = params,
		clear_region = { from = { cursor[1] - 1, start }, to = { cursor[1] - 1, cursor[2] } },
	})
	callback()
end

return Source
