-- C / C++: clangd com clang-tidy, hints e indexacao em background.
-- Checks do clang-tidy, includes e inlay hints ficam em clangd/config.yaml (raiz do nvim).
return {
  clangd = {
    -- faz o clangd ler <config do nvim>/clangd/config.yaml, versionado junto
    cmd_env = { XDG_CONFIG_HOME = vim.fn.stdpath("config") },
    cmd = {
      "clangd",
      "--background-index",
      "--clang-tidy",
      "--completion-style=detailed",
      "--header-insertion=iwyu",
      "--function-arg-placeholders=1",
      "--all-scopes-completion",
      "--pch-storage=memory", -- mais rapido, usa mais RAM
    },
    init_options = {
      -- usado quando nao ha compile_commands.json no projeto
      fallbackFlags = { "-Wall", "-Wextra", "-Wpedantic" },
    },
  },
}
