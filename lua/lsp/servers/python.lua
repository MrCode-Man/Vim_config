-- Python: basedpyright faz tipos/semantica, ruff faz lint (sem hover),
-- pylsp + pylsp-rope (instalado globalmente via pipx) faz refatoracoes (extract method etc.)

return {
  basedpyright = {
    settings = {
      basedpyright = {
        disableOrganizeImports = true, -- imports ficam por conta do ruff (sem brigar)
        analysis = {
          typeCheckingMode = "standard",
          autoSearchPaths = true,
          useLibraryCodeForTypes = true,
          diagnosticMode = "workspace",
          autoImportCompletions = true,
          inlayHints = {
            variableTypes = true,
            callArgumentNames = true,
            functionReturnTypes = true,
            genericTypes = false,
          },
        },
      },
    },
  },

  ruff = {
    init_options = {
      settings = {
        logLevel = "warn",
        -- preview libera fixes que o ruff estável só descreve ("help: Replace with
        -- `Path.open()`"). As regras novas de preview continuam desligadas, e os fixes
        -- de PTH ficam marcados como "unsafe". Os fixes só são aplicados pelo <leader>la.
        configuration = {
          lint = {
            ["explicit-preview-rules"] = true,
            ["extend-unsafe-fixes"] = { "PTH" },
          },
        },
        lint = {
          preview = true,
          -- E/F = padrao; o resto pega bugs reais e modernizacao de codigo
          select = { "E", "F", "I", "B", "UP", "SIM", "C4", "PERF", "RUF", "PL", "N", "PTH", "ASYNC" },
          -- pylint: numero magico, funcao com muito argumento/ramo/linha (barulhento, principalmente com pandas)
          ignore = { "PLR2004", "PLR0911", "PLR0912", "PLR0913", "PLR0915" },
        },
      },
    },
    on_attach = function(client)
      client.server_capabilities.hoverProvider = false
    end,
  },

  -- Só para refatorações do pylsp-rope (<leader>la no visual: Extract method, Extract variable etc.).
  -- Fica fora do Mason (ver lua/plugins/lsp.lua): instalado globalmente via pipx com pylsp-rope.
  pylsp = {
    -- Em arquivos .py soltos (sem pyproject.toml/.git), usa a pasta do arquivo como raiz
    -- porque o pylsp-rope precisa de um root_path valido para criar o projeto do rope.
    root_dir = function(bufnr, on_dir)
      local fname = vim.api.nvim_buf_get_name(bufnr)
      if fname == "" then
        return
      end
      local root = vim.fs.root(fname, {
        "pyproject.toml",
        "setup.py",
        "setup.cfg",
        "requirements.txt",
        "Pipfile",
        ".git",
      })
      on_dir(root or vim.fs.dirname(fname))
    end,
    settings = {
      pylsp = {
        plugins = {
          pylsp_rope = { enabled = true, rename = false },
          autopep8 = { enabled = false },
          flake8 = { enabled = false },
          folding = { enabled = false },
          jedi_completion = { enabled = false },
          jedi_definition = { enabled = false },
          jedi_highlight = { enabled = false },
          jedi_hover = { enabled = false },
          jedi_references = { enabled = false },
          jedi_rename = { enabled = false },
          jedi_signature_help = { enabled = false },
          jedi_symbols = { enabled = false },
          jedi_type_definition = { enabled = false },
          mccabe = { enabled = false },
          preload = { enabled = false },
          pycodestyle = { enabled = false },
          pydocstyle = { enabled = false },
          pyflakes = { enabled = false },
          pylint = { enabled = false },
          rope_autoimport = { enabled = false },
          rope_completion = { enabled = false },
          yapf = { enabled = false },
        },
      },
    },
    handlers = {
      ["textDocument/publishDiagnostics"] = function() end,
    },
    on_attach = function(client)
      -- O pylsp anuncia todas as capabilities mesmo com os plugins desligados;
      -- mantemos só codeAction e executeCommand para não duplicar basedpyright/ruff.
      local caps = client.server_capabilities
      caps.codeLensProvider = nil
      caps.completionProvider = nil
      caps.definitionProvider = false
      caps.documentFormattingProvider = false
      caps.documentHighlightProvider = false
      caps.documentRangeFormattingProvider = false
      caps.documentSymbolProvider = false
      caps.foldingRangeProvider = false
      caps.hoverProvider = false
      caps.referencesProvider = false
      caps.renameProvider = false
      caps.signatureHelpProvider = nil
      caps.typeDefinitionProvider = false
    end,
  },
}
