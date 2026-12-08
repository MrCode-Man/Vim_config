return {
  -- Formatador de código (conform): ajusta indentação, espaços e imports.
  -- Formata sozinho ao salvar; <leader>lf formata na hora; <leader>lF liga/desliga o automático.
  -- Só carrega quando necessário (primeiro :w, <leader>lf/lF ou :ConformInfo), não no boot.
  {
    "stevearc/conform.nvim",
    event = "BufWritePre",
    cmd = "ConformInfo",
    init = function()
      vim.g.formatar_ao_salvar = true
    end,
    keys = {
      {
        "<leader>lf",
        function()
          require("conform").format({ lsp_format = "fallback", async = false, timeout_ms = 1000 })
        end,
        mode = { "n", "v" },
        desc = "LSP: formatar código",
      },
      {
        "<leader>lF",
        function()
          vim.g.formatar_ao_salvar = not vim.g.formatar_ao_salvar
          vim.notify("Formatar ao salvar: " .. tostring(vim.g.formatar_ao_salvar))
        end,
        desc = "LSP: alternar formatar ao salvar",
      },
    },
    opts = {
      formatters_by_ft = {
        lua = { "stylua" },
        python = { "ruff_organize_imports", "ruff_format" },
        rust = { "rustfmt", lsp_format = "fallback" },
        cs = { lsp_format = "prefer" }, -- Roslyn: segue o .editorconfig e ordena os `using`
        c = { "clang-format" },
        cpp = { "clang-format" },
        ["_"] = { "trim_whitespace" },
      },
      formatters = {
        -- sem .clang-format no projeto, usa 4 espacos (o padrao LLVM seria 2)
        ["clang-format"] = {
          prepend_args = function(_, ctx)
            if vim.fs.root(ctx.dirname, { ".clang-format", "_clang-format" }) then
              return {} -- o estilo do projeto manda
            end
            return { "--style={BasedOnStyle: LLVM, IndentWidth: 4}" }
          end,
        },
      },
      format_on_save = function(bufnr)
        if not vim.g.formatar_ao_salvar then
          return nil
        end
        -- com marcadores de conflito no arquivo, formatar só bagunçaria
        local conflito = vim.api.nvim_buf_call(bufnr, function()
          return vim.fn.search([[^\(<<<<<<<\|>>>>>>>\) ]], "nw") > 0
        end)
        if conflito then
          return nil
        end
        return { timeout_ms = 1000, lsp_format = "fallback" }
      end,
    },
  },
}
