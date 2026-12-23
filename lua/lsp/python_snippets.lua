-- Python: o basedpyright (diferente do rust-analyzer, clangd e lua_ls) não envia
-- snippets com `()` e argumentos ao autocompletar uma função/método — ele só manda
-- o nome. Este módulo ouve o `confirm_done` do nvim-cmp (só em arquivos Python):
-- insere `()`, consulta `textDocument/signatureHelp` no basedpyright e expande os
-- argumentos obrigatórios como snippet do LuaSnip (Tab / Shift-Tab pula entre eles).

local M = {}

-- Procura `=` no nível raiz (ignora `=` dentro de [], (), {} ou strings).
-- Usado para distinguir parâmetros opcionais (com valor padrão) dos obrigatórios.
local function tem_valor_padrao(param)
  local nivel = 0
  local aspa = nil
  local escape = false

  for i = 1, #param do
    local c = param:sub(i, i)
    if escape then
      escape = false
    elseif aspa then
      if c == "\\" then
        escape = true
      elseif c == aspa then
        aspa = nil
      end
    elseif c == "'" or c == '"' then
      aspa = c
    elseif c == "(" or c == "[" or c == "{" then
      nivel = nivel + 1
    elseif c == ")" or c == "]" or c == "}" then
      if nivel > 0 then nivel = nivel - 1 end
    elseif c == "=" and nivel == 0 then
      return true
    end
  end

  return false
end

local function byte_pos(str, idx, encoding)
  if encoding == "utf-8" or idx == 0 then return idx end
  -- Neovim 0.11+ recebe encoding como 2º arg; versões anteriores usam boolean (utf16)
  local ok, pos = pcall(vim.str_byteindex, str, encoding, idx)
  if ok then return pos end
  ok, pos = pcall(vim.str_byteindex, str, idx, encoding == "utf-16")
  return ok and pos or idx
end

local function texto_do_parametro(sig_label, param_label, encoding)
  if type(param_label) == "string" then
    return param_label
  end
  if type(param_label) == "table" and #param_label == 2 then
    local inicio = byte_pos(sig_label, param_label[1], encoding)
    local fim = byte_pos(sig_label, param_label[2], encoding)
    return sig_label:sub(inicio + 1, fim)
  end
  return nil
end

-- Devolve: partes (lista de placeholders LuaSnip), total_params (sem `/` e `*`)
local function extrair_argumentos(sig, encoding)
  local partes = {}
  local total_params = 0
  local somente_nomeado = false
  local tabstop = 1

  for _, param in ipairs(sig.parameters or {}) do
    local bruto = texto_do_parametro(sig.label or "", param.label, encoding)
    if bruto then
      local p = vim.trim(bruto)
      if p == "*" then
        somente_nomeado = true
      elseif p ~= "" and p ~= "/" then
        total_params = total_params + 1
        -- Pula *args, **kwargs e parâmetros com valor padrão
        if p:sub(1, 1) ~= "*" and not tem_valor_padrao(p) then
          local nome = p:match("^([%a_][%w_]*)")
          if nome then
            if somente_nomeado then
              partes[#partes + 1] = string.format("%s=${%d:%s}", nome, tabstop, nome)
            else
              partes[#partes + 1] = string.format("${%d:%s}", tabstop, nome)
            end
            tabstop = tabstop + 1
          end
        end
      end
    end
  end

  return partes, total_params
end

local function deve_ignorar_contexto(line, col)
  -- Já existe `(` logo após o cursor
  if line:sub(col + 1, col + 1) == "(" then
    return true
  end

  local antes = line:sub(1, col):gsub("[%w_]+$", "")
  local trimmed = vim.trim(antes)

  if trimmed == "def" or trimmed == "async def" or trimmed == "class" or trimmed == "del" then
    return true
  end
  if trimmed:match("^import%s") or trimmed == "import" then
    return true
  end
  if trimmed:match("^from%s+[%w_.]+%s+import") then
    return true
  end
  if trimmed:match("^@") then
    return true
  end

  return false
end

function M.setup(cmp, luasnip)
  local tipos_chamaveis = {
    [cmp.lsp.CompletionItemKind.Function] = true,
    [cmp.lsp.CompletionItemKind.Method] = true,
    [cmp.lsp.CompletionItemKind.Constructor] = true,
  }

  cmp.event:on("confirm_done", function(evt)
    local buf = vim.api.nvim_get_current_buf()
    if vim.bo[buf].filetype ~= "python" then return end
    if evt.commit_character then return end

    local entry = evt.entry
    if not entry or not entry.source or entry.source.name ~= "nvim_lsp" then return end

    local item = entry:get_completion_item()
    if not item or not tipos_chamaveis[item.kind] then return end
    -- Se algum dia o servidor passar a mandar snippet próprio, respeita ele
    if item.insertTextFormat == 2 then return end

    local texto_inserido = (item.textEdit and item.textEdit.newText) or item.insertText or item.label or ""
    if texto_inserido:find("%(") then return end

    local source_inner = entry.source.source
    local client = (source_inner and source_inner.client)
      or vim.lsp.get_clients({ bufnr = buf, name = "basedpyright" })[1]
    if not client or not client:supports_method("textDocument/signatureHelp") then return end

    -- vim.schedule garante que edições extras do auto-import (additionalTextEdits)
    -- já foram aplicadas e o cursor está na linha/coluna final.
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(buf) then return end
      if vim.api.nvim_get_current_buf() ~= buf or vim.fn.mode() ~= "i" then return end

      local row, col = unpack(vim.api.nvim_win_get_cursor(0))
      local line = vim.api.nvim_get_current_line()
      if deve_ignorar_contexto(line, col) then return end

      -- Insere `()` direto (sem disparar nvim-autopairs em duplicidade)
      vim.api.nvim_buf_set_text(buf, row - 1, col, row - 1, col, { "()" })
      vim.api.nvim_win_set_cursor(0, { row, col + 1 })

      local tick = vim.api.nvim_buf_get_changedtick(buf)
      local encoding = client.offset_encoding or "utf-16"
      local params = vim.lsp.util.make_position_params(0, encoding)

      client:request("textDocument/signatureHelp", params, function(err, result)
        if err or not result or not result.signatures or #result.signatures == 0 then
          return
        end
        -- Se o usuário já digitou ou moveu o cursor enquanto esperava a resposta, não mexe
        if not vim.api.nvim_buf_is_valid(buf) then return end
        if vim.api.nvim_get_current_buf() ~= buf or vim.fn.mode() ~= "i" then return end
        if vim.api.nvim_buf_get_changedtick(buf) ~= tick then return end
        local r, c = unpack(vim.api.nvim_win_get_cursor(0))
        if r ~= row or c ~= col + 1 then return end

        local idx = (result.activeSignature or 0) + 1
        local sig = result.signatures[idx] or result.signatures[1]
        if not sig or not sig.parameters or #sig.parameters == 0 then
          -- Sem parâmetros explícitos: só sai dos `()` se a assinatura realmente for `()`
          if sig and sig.label and sig.label:find("%(%s*%)") then
            vim.api.nvim_win_set_cursor(0, { row, col + 2 })
          end
          return
        end

        local partes, total_params = extrair_argumentos(sig, encoding)
        if #partes > 0 then
          -- Substitui `()` por `(${1:arg1}, ${2:arg2})$0` para o Tab final sair dos `)`
          vim.api.nvim_buf_set_text(buf, row - 1, col, row - 1, col + 2, { "" })
          vim.api.nvim_win_set_cursor(0, { row, col })
          luasnip.lsp_expand("(" .. table.concat(partes, ", ") .. ")$0")
        elseif total_params == 0 then
          -- Função sem argumentos: coloca o cursor depois de `()`
          vim.api.nvim_win_set_cursor(0, { row, col + 2 })
        end
      end, buf)
    end)
  end)
end

return M
