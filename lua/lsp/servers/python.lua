-- Python: basedpyright faz tipos/semantica, ruff faz lint (sem hover, pra nao duplicar)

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
}
