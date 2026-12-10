-- C / C++: clangd com clang-tidy, hints e indexacao em background.
-- Checks do clang-tidy, includes e inlay hints ficam em lua/lsp/servers/clangd/config.yaml.
return {
  clangd = {
    -- faz o clangd ler lua/lsp/servers/clangd/config.yaml (o nome da pasta "clangd" é obrigatório)
    cmd_env = { XDG_CONFIG_HOME = vim.fn.stdpath("config") .. "/lua/lsp/servers" },
    cmd = {
      "clangd",
      "--background-index",
      "--clang-tidy",
      "--completion-style=detailed",
      "--header-insertion=iwyu",
      "--function-arg-placeholders=1",
      "--all-scopes-completion",
      "--pch-storage=memory", -- mais rapido, usa mais RAM
      "--header-insertion-decorators", -- marca com • a sugestão que vai adicionar um #include
      "--rename-file-limit=0", -- renomear sem teto de arquivos (padrão: 50)
      "--limit-references=0", -- find usages mostra todos (padrão: 1000)
      -- deixa o clangd perguntar ao gcc/g++ do sistema onde ficam os headers dele
      -- No Windows (MSYS2/MinGW) o caminho seria:
      --   "--query-driver=C:/msys64/ucrt64/bin/*gcc*,C:/msys64/ucrt64/bin/*g++*",
      "--query-driver=/usr/bin/*gcc*,/usr/bin/*g++*",
      "-j=4", -- limita a indexação pra não estourar a RAM
    },
    init_options = {
      -- usado quando nao ha compile_commands.json no projeto
      fallbackFlags = { "-Wall", "-Wextra", "-Wpedantic" },
    },
  },
}
