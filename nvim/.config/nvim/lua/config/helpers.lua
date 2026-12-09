-- Shared helper functions used across multiple plugins
local M = {}

-- Global flag to toggle between service-scoped and global root detection
M.use_global_lsp_root = false

-- Find the service/project root directory using root markers
M.find_service_root = function(start_path)
  return vim.fs.root(start_path, { "main.go", "README.md", "go.mod", "LICENSE" })
end

-- Wrapper for LSP config that takes bufnr and callback (for backwards compatibility)
-- Can toggle between service-scoped root and the root of the buffer's wearedev
-- checkout (the main checkout or a worktree)
M.service_root_dir_lsp = function(bufnr, cb)
  local buffer_filepath = vim.api.nvim_buf_get_name(bufnr)
  if M.use_global_lsp_root then
    cb(vim.fs.root(buffer_filepath, "go.mod"))
  else
    cb(M.find_service_root(buffer_filepath))
  end
end

return M
