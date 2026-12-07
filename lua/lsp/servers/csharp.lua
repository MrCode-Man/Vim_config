-- C#: Roslyn (o motor do Visual Studio) + analisadores do .NET como linter.
-- Precisa do SDK do .NET (guia em csharp.txt) e de um .sln/.slnx ou .csproj no projeto.
-- O resto (cmd, root_dir, ações com submenu) vem do roslyn_ls do nvim-lspconfig.
return {
  roslyn_ls = {
    cmd_env = {
      -- liga as regras recomendadas dos analisadores (CAxxxx), como o clippy/clang-tidy.
      -- Vale só no editor, e o <AnalysisLevel> do .csproj tem prioridade.
      AnalysisLevel = "latest-recommended",
    },
    settings = {
      ["csharp|background_analysis"] = {
        dotnet_analyzer_diagnostics_scope = "fullSolution", -- erros do projeto inteiro
        dotnet_compiler_diagnostics_scope = "fullSolution",
      },
      ["csharp|completion"] = {
        dotnet_show_completion_items_from_unimported_namespaces = true, -- auto-import
        dotnet_show_name_completion_suggestions = true,
        dotnet_provide_regex_completions = true,
      },
      ["csharp|inlay_hints"] = {
        csharp_enable_inlay_hints_for_types = true,
        csharp_enable_inlay_hints_for_implicit_variable_types = true,
        csharp_enable_inlay_hints_for_lambda_parameter_types = true,
        csharp_enable_inlay_hints_for_implicit_object_creation = true,
        dotnet_enable_inlay_hints_for_parameters = true,
        dotnet_enable_inlay_hints_for_literal_parameters = true,
        dotnet_enable_inlay_hints_for_indexer_parameters = true,
        dotnet_enable_inlay_hints_for_object_creation_parameters = true,
        dotnet_enable_inlay_hints_for_other_parameters = true,
      },
      ["csharp|code_lens"] = {
        dotnet_enable_references_code_lens = true,
        dotnet_enable_tests_code_lens = false, -- o "Run test" depende do VS Code
      },
      ["csharp|symbol_search"] = {
        dotnet_search_reference_assemblies = true,
      },
      ["csharp|formatting"] = {
        dotnet_organize_imports_on_format = true, -- ordena os `using` ao formatar
      },
    },
    commands = {
      -- clique no "N references" do code lens (<leader>ln): lista os usos
      ["roslyn.client.peekReferences"] = function(comando, ctx)
        local client = assert(vim.lsp.get_client_by_id(ctx.client_id))
        local uri, posicao = comando.arguments[1], comando.arguments[2]
        client:request("textDocument/references", {
          textDocument = { uri = uri },
          position = posicao,
          context = { includeDeclaration = false },
        }, function(erro, locais)
          if erro or not locais or #locais == 0 then
            return vim.notify("Nenhuma referência encontrada")
          end
          vim.fn.setqflist({}, " ", {
            title = "Referências",
            items = vim.lsp.util.locations_to_items(locais, client.offset_encoding),
          })
          vim.cmd("copen")
        end, ctx.bufnr)
      end,
    },
  },
}
