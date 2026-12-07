-- Minimal Neovim 0.10+ LSP + Proof-Gutter Wiring for Enchant (`ec lsp`)
-- Drop into ~/.config/nvim/lua/enchant.lua and call `require("enchant").setup()`.

local M = {}

function M.setup(opts)
  opts = opts or {}
  local cmd = opts.cmd or { "ec", "lsp" }

  vim.filetype.add({
    extension = {
      ec = "clojure",
      bl = "clojure",
    },
  })

  vim.api.nvim_create_autocmd("FileType", {
    pattern = { "clojure", "enchant", "org" },
    callback = function(ev)
      local fname = vim.api.nvim_buf_get_name(ev.buf)
      if not (fname:match("%.ec$") or fname:match("%.bl$") or fname:match("%.ec%.org$") or fname:match("%.bl%.org$")) then
        return
      end
      vim.lsp.start({
        name = "enchant-lsp",
        cmd = cmd,
        root_dir = vim.fs.root(ev.buf, { ".git", "priv", "enchant-native" }) or vim.fn.getcwd(),
        on_attach = function(_client, bufnr)
          if vim.lsp.inlay_hint then
            vim.lsp.inlay_hint.enable(true, { bufnr = bufnr })
          end
          vim.keymap.set("n", "<leader>ep", function()
            vim.cmd("!ec probe " .. vim.fn.shellescape(fname))
          end, { buffer = bufnr, desc = "Enchant: Probe current file (<5ms)" })
          vim.keymap.set("n", "<leader>ev", function()
            vim.cmd("!ec verify --deep " .. vim.fn.shellescape(fname))
          end, { buffer = bufnr, desc = "Enchant: Deep verify current file" })
        end,
      })
    end,
  })
end

return M
