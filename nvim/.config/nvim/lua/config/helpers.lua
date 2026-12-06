-- Shared helper functions used across multiple plugins
local M = {}

-- Global flag to toggle between service-scoped and global root detection
M.use_global_lsp_root = false

-- Find the service/project root directory using root markers
M.find_service_root = function(start_path)
  return vim.fs.root(start_path, { "main.go", "README.md", "go.mod", "LICENSE" })
end

-- Wrapper for LSP config that takes bufnr and callback (for backwards compatibility)
-- Can toggle between service-scoped root and global wearedev root
M.service_root_dir_lsp = function(bufnr, cb)
  if M.use_global_lsp_root then
    local global_root = vim.fn.expand("~/src/github.com/monzo/wearedev")
    cb(global_root)
  else
    local buffer_filepath = vim.api.nvim_buf_get_name(bufnr)
    local root_directory = M.find_service_root(buffer_filepath)
    cb(root_directory)
  end
end

return M
