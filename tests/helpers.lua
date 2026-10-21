local M = {}

local root = vim.fn.getcwd()
local luasnip_path = vim.env.LUASNIP_PATH or (vim.fn.stdpath("data") .. "/lazy/LuaSnip")
assert(vim.fn.isdirectory(luasnip_path) == 1, "Set LUASNIP_PATH to a LuaSnip checkout")
vim.opt.runtimepath:prepend(luasnip_path)
vim.opt.runtimepath:prepend(root)

M.luasnip = require("luasnip")
M.plugin = vim.env.VLS_MODULE and dofile(vim.env.VLS_MODULE) or require("vscode-latex-snippets")
M.plugin.snippets_dir = root .. "/snippets"
M.directory = vim.fn.tempname()
vim.fn.mkdir(M.directory, "p")
M.events = 0
vim.api.nvim_create_autocmd("User", {
	pattern = "VscodeLatexSnippetsReloaded",
	callback = function()
		M.events = M.events + 1
	end,
})

function M.write(path, lines)
	vim.fn.writefile(lines, path)
end

function M.project(name, lines, packages)
	local path = M.directory .. "/" .. name .. ".tex"
	M.write(path, lines)
	local bufnr = vim.api.nvim_create_buf(true, false)
	vim.api.nvim_buf_set_name(bufnr, path)
	vim.bo[bufnr].filetype = "tex"
	vim.b[bufnr].vimtex = { tex = path, root = M.directory, packages = packages or {} }
	return bufnr, path
end

function M.reload(bufnr, force)
	local previous = M.events
	M.plugin.reload_snippets(bufnr, force)
	assert(
		vim.wait(10000, function()
			return M.events > previous
		end, 1),
		"Project scan timed out"
	)
end

function M.run(fn)
	local ok, err = xpcall(fn, debug.traceback)
	vim.fn.delete(M.directory, "rf")
	if not ok then
		io.stderr:write(err .. "\n")
		vim.cmd("cquit 1")
	end
	vim.cmd("qa!")
end

return M
