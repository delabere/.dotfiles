local path = require("plenary.path")
local helpers = require("config.helpers")

local servers = {
  "pyright",
  "marksman",
  -- "kotlin_language_server",
  -- "templ",
  -- "html",
  "svelte",
  "gopls",
  -- "protols",
  -- "pbls", -- protobuf
  -- "buf_ls",
  -- "htmx",
  -- "tsserver",
  -- "yaml-language-server",
}

for _, lsp in ipairs(servers) do
  vim.lsp.enable(lsp)
end

return {
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        -- fetch missing flake inputs without stopping to ask on every nix file
        nil_ls = { settings = { ["nil"] = { nix = { flake = { autoArchive = true } } } } },
      },
    },
  },
  {
    dir = "~",
    enabled = path:new(os.getenv("HOME") .. "/src/github.com/monzo/wearedev"):exists(),
    config = function()
      -- The gopls setup below: module mode in worktrees, a cached go list and
      -- a self-managed daemon. GOPLS_SPEEDUPS=0 falls back to plain GOPATH-mode
      -- gopls on -remote=auto, which is fast but resolves a worktree's imports
      -- to the main checkout.
      local speedups = vim.env.GOPLS_SPEEDUPS ~= "0"
      local main_checkout = vim.fn.expand("~/src/github.com/monzo/wearedev")
      -- gopls/bin/go replays gopls's whole-repo `go list` (60-175s in the monorepo),
      -- or patches it when only some packages changed; see gopls/golistcache.
      local go_wrapper_dir = vim.fn.stdpath("config") .. "/gopls/bin"

      -- One gopls daemon serves every nvim, as -remote=auto would. It's started
      -- here rather than by -remote=auto because each forwarder process trims
      -- the cache it shares with the daemon to gopls's default 1GB budget five
      -- minutes after starting, regardless of maxFileCacheBytes, which only the
      -- daemon receives. Forwarders get a cache of their own to trim instead.
      local forwarder_cache = vim.fn.stdpath("cache") .. "/gopls-forwarder"
      -- Named after the gopls binary, so an upgraded gopls gets a new daemon.
      local function daemon_socket()
        local gopls = vim.uv.fs_realpath(vim.fn.exepath("gopls")) or "gopls"
        return vim.fs.joinpath(
          os.getenv("TMPDIR") or "/tmp",
          ("gopls-nvim.%s.%s"):format(os.getenv("USER") or "user", vim.fn.sha256(gopls):sub(1, 8))
        )
      end

      -- connect_error is nil when the daemon accepts a connection.
      local function connect_error(socket)
        local pipe = assert(vim.uv.new_pipe(false))
        local done, result = false, "ETIMEDOUT"
        pipe:connect(socket, function(err)
          result, done = err, true
        end)
        vim.wait(1000, function() return done end, 10)
        pipe:close()
        return result
      end

      local function ensure_daemon(socket)
        if vim.fn.executable("gopls") == 0 then
          return false
        end
        local err = connect_error(socket)
        if err == nil then
          return true
        end
        if err == "ECONNREFUSED" then
          os.remove(socket) -- left by a daemon that has exited
        elseif err ~= "ENOENT" then
          return true -- a daemon is there but slow to answer
        end
        local job = vim.fn.jobstart({
          "env", "-u", "GOPLSCACHE", "PATH=" .. go_wrapper_dir .. ":" .. vim.env.PATH,
          "gopls", "serve", "-listen=unix;" .. socket, "-listen.timeout=1m",
        }, { detach = true })
        if job <= 0 then
          return false
        end
        vim.wait(5000, function() return vim.uv.fs_stat(socket) ~= nil end, 20)
        return true
      end

      if not speedups then
        vim.lsp.config("gopls", {
          cmd = { "env", "GO111MODULE=off", "gopls", "-remote=auto" },
          root_dir = helpers.service_root_dir_lsp,
          filetypes = { "go" },
        })
      else
        vim.lsp.config("gopls", {
          -- GOPATH mode loads the whole monorepo about a minute faster than module
          -- mode, but it only resolves imports correctly in the checkout that sits
          -- at its $GOPATH/src path. In a worktree it would resolve
          -- them to the main checkout, so worktrees use module mode.
          cmd = function(dispatchers, config)
            local socket = daemon_socket()
            local cmd = { "env" }
            if config.root_dir and vim.fs.root(config.root_dir, "go.mod") == main_checkout then
              table.insert(cmd, "GO111MODULE=off")
            end
            if ensure_daemon(socket) then
              vim.list_extend(cmd, { "GOPLSCACHE=" .. forwarder_cache, "gopls", "-remote=unix;" .. socket })
            else
              table.insert(cmd, "gopls")
            end
            return vim.lsp.rpc.start(cmd, dispatchers, {
              cwd = config.cmd_cwd,
              env = config.cmd_env,
              detached = config.detached,
            })
          end,
          root_dir = helpers.service_root_dir_lsp,
          filetypes = { "go" },
          -- gopls applies process-wide options such as maxFileCacheBytes only from
          -- initializationOptions; under settings it ignores them.
          init_options = {
            -- a whole-repo index is ~1.6GB of cache content, over the
            -- 1GB default; room for several checkouts' indexes at once
            maxFileCacheBytes = 20 * 1000 * 1000 * 1000,
          },
          settings = {
            gopls = {
              -- module mode still lists the whole repo, but this limits
              -- type-checking and diagnostics to packages under the root
              expandWorkspaceToModule = false,
            },
          },
          -- In module mode gopls lists the whole repo even when rooted at one
          -- service. The go wrapper hands it just the root's packages and their
          -- deps instead, which starts several times faster in a third the RAM.
          before_init = function(_, config)
            local module_root = config.root_dir and vim.fs.root(config.root_dir, "go.mod")
            if module_root and module_root ~= main_checkout and module_root ~= config.root_dir then
              config.settings = vim.tbl_deep_extend("force", config.settings or {}, {
                gopls = { env = { GOLIST_CACHE_SCOPE = config.root_dir } },
              })
            end
          end,
        })
      end

      -- vim.lsp.config("protols", {
      --   root_dir = helpers.service_root_dir_lsp,
      -- })

      vim.lsp.config("protols_go", {
        cmd = { "protols", "serve", "--stdio", "--default-log-level", "info" },
        filetypes = { "proto" },
        root_dir = helpers.service_root_dir_lsp,
      })

      vim.lsp.enable("protols_go")

      vim.lsp.config("yamlls", {
        settings = {
          yaml = {
            format = {
              enable = true,
            },
            schemas = {
              [vim.fn.expand("~") .. "/src/github.com/monzo/wearedev/libraries/cassandra/schema/schema.bundled.generated.json"] = "*/config/schema.yml",
            },
          },
        },
      })
      vim.lsp.enable("yamlls")

      -- Command to toggle between service-scoped and global LSP root
      vim.api.nvim_create_user_command("LspToggleGlobalRoot", function()
        helpers.use_global_lsp_root = not helpers.use_global_lsp_root
        local mode = helpers.use_global_lsp_root and "global (wearedev)" or "service-scoped"
        vim.notify("LSP root mode: " .. mode, vim.log.levels.INFO)

        -- Restart gopls to apply new root directory
        vim.cmd("LspRestart gopls")
      end, { desc = "Toggle between service-scoped and global LSP root" })
    end,
  },
}
