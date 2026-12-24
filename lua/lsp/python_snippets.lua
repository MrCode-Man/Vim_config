-- Python: o basedpyright (diferente do rust-analyzer, clangd e lua_ls) não envia
-- snippets com `()` e argumentos ao autocompletar uma função/método/classe — ele só
-- manda o nome. Este módulo ouve o `confirm_done` do nvim-cmp (só em arquivos Python):
-- insere `()`, consulta `textDocument/signatureHelp` no basedpyright e expande os
-- argumentos obrigatórios como snippet do LuaSnip (Tab / Shift-Tab pula entre eles).
-- Também cobre variáveis/campos/propriedades/constantes chamáveis (lambda, Callable,
-- partial, aliases de classe) consultando `textDocument/hover` antes de inserir `()`.

local M = {}

local KEYWORDS_BLOCO_SEM_EXPR = {
  ["else"] = true,
  ["try"] = true,
  ["finally"] = true,
  ["except"] = true,
  ["default"] = true,
}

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

local function indice_argumento(arg_list, child)
  local idx = 0
  for i = 0, arg_list:named_child_count() - 1 do
    local c = arg_list:named_child(i)
    if c == child then
      return idx + 1
    end
    idx = idx + 1
  end
  return nil
end

-- Usa a árvore do Treesitter (quando disponível) para evitar `()` em anotações de
-- tipo, herança de classe, `except`, imports multilinha, `isinstance`/`issubclass`/`cast`.
local function contexto_ignorado_treesitter(buf, row, col)
  local ok_parser, parser = pcall(vim.treesitter.get_parser, buf, "python")
  if not ok_parser or not parser then return false end

  local ok_trees, trees = pcall(parser.parse, parser)
  if not ok_trees or not trees or not trees[1] then return false end

  local root = trees[1]:root()
  local target_col = math.max(col - 1, 0)
  local node = root:named_descendant_for_range(row - 1, target_col, row - 1, target_col)
  if not node then return false end

  local filho = nil
  local atual = node
  while atual do
    local tipo = atual:type()

    if tipo == "type"
      or tipo == "type_alias_statement"
      or tipo == "import_from_statement"
      or tipo == "import_statement"
      or tipo == "except_clause"
    then
      return true
    end

    -- Herança: `class Sub(Base, Outra):`
    if tipo == "argument_list" then
      local pai = atual:parent()
      if pai then
        if pai:type() == "class_definition" then
          return true
        end
        if pai:type() == "call" and filho then
          local fn_node = pai:field("function")[1]
          if fn_node then
            local ok_txt, fn_name = pcall(vim.treesitter.get_node_text, fn_node, buf)
            if ok_txt and fn_name then
              local arg_idx = indice_argumento(atual, filho)
              if (fn_name == "isinstance" or fn_name == "issubclass") and arg_idx and arg_idx >= 2 then
                return true
              end
              if fn_name == "cast" and arg_idx == 1 then
                return true
              end
            end
          end
        end
      end
    end

    filho = atual
    atual = atual:parent()
  end

  return false
end

local function deve_ignorar_contexto(buf, row, col, line)
  -- Já existe `(` ou `.` logo após o cursor
  local prox = line:sub(col + 1, col + 1)
  if prox == "(" or prox == "." then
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
  if trimmed == "except" or trimmed:match("^except%s") then
    return true
  end
  if trimmed:match("^type%s+[%a_][%w_]*%s*=$") then
    return true
  end
  -- Retorno de função (inclusive dentro de generic ainda aberto: `-> list[`)
  if antes:match("%->%s*$") or antes:match("%->[^=:]*%[[^%]]*$") then
    return true
  end
  -- Herança de classe na mesma linha (mesmo sem `)` fechado ainda)
  if antes:match("^%s*class%s+[%a_][%w_]*%s*%([^%)]*$") then
    return true
  end
  -- Anotação de variável na mesma linha (`x: MinhaClasse`, `x: list[MinhaClasse`)
  local nome_anotado = antes:match("^%s*([%a_][%w_]*)%s*:%s*$")
  if nome_anotado and not KEYWORDS_BLOCO_SEM_EXPR[nome_anotado] then
    return true
  end
  local nome_generic = antes:match("^%s*([%a_][%w_]*)%s*:[^=:]*%[[^%]]*$")
  if nome_generic and not KEYWORDS_BLOCO_SEM_EXPR[nome_generic] then
    return true
  end
  -- Anotação de parâmetro na mesma linha (`def f(x: MinhaClasse`, `def f(a, x: MinhaClasse`)
  if antes:match("def%s+[%a_][%w_]*%s*%([^%)=]*[%a_][%w_]*%s*:%s*$")
    or antes:match("def%s+[%a_][%w_]*%s*%([^%)]*,%s*[%a_][%w_]*%s*:%s*$")
  then
    return true
  end
  -- isinstance / issubclass (2º arg) e cast (1º arg) na mesma linha
  if antes:match("%f[%a_]isinstance%s*%([^,]+,%s*$")
    or antes:match("%f[%a_]issubclass%s*%([^,]+,%s*$")
    or antes:match("%f[%a_]cast%s*%(%s*$")
  then
    return true
  end

  return contexto_ignorado_treesitter(buf, row, col)
end

local function texto_assinatura_hover(result)
  if not result or not result.contents then return nil end
  local c = result.contents
  local texto
  if type(c) == "string" then
    texto = c
  elseif type(c) == "table" then
    if type(c.value) == "string" then
      texto = c.value
    elseif c[1] then
      texto = type(c[1]) == "string" and c[1] or c[1].value
    end
  end
  if not texto then return nil end

  -- Pega só o primeiro bloco de código (ou primeira linha), ignorando docstrings
  return texto:match("```python%s*\n(.-)\n```")
    or texto:match("```%s*\n(.-)\n```")
    or texto:match("^([^\n]+)")
end

local function eh_assinatura_chamavel(bloco)
  if not bloco or bloco == "" then return false end
  if bloco:match("^%s*%(class%)")
    or bloco:match("^%s*%(function%)")
    or bloco:match("^%s*%(method%)")
    or bloco:match("^%s*class%s")
    or bloco:match("^%s*def%s")
  then
    return true
  end

  local tipo = bloco:match(":%s*(.+)$")
  if not tipo then return false end
  tipo = vim.trim(tipo)

  -- Ignora uniões com None (ex.: `Callable[[], None] | None`)
  if tipo:match("|%s*None%s*$") then
    return false
  end

  return tipo:match("^type%[") ~= nil
    or tipo:match("^Type%[") ~= nil
    or tipo:match("^Callable%[") ~= nil
    or tipo:match("^partial%[") ~= nil
    or tipo:match("^functools%.partial%[") ~= nil
    or tipo:match("^%b()%s*%->") ~= nil
end

local function contexto_ainda_valido(buf, row, col, tick)
  if not vim.api.nvim_buf_is_valid(buf) then return false end
  if vim.api.nvim_get_current_buf() ~= buf or vim.fn.mode() ~= "i" then return false end
  if tick and vim.api.nvim_buf_get_changedtick(buf) ~= tick then return false end
  local r, c = unpack(vim.api.nvim_win_get_cursor(0))
  return r == row and c == col
end

local function inserir_e_expandir(buf, client, luasnip, row, col, desfazer_se_sem_assinatura)
  -- Insere `()` direto (sem disparar nvim-autopairs em duplicidade)
  vim.api.nvim_buf_set_text(buf, row - 1, col, row - 1, col, { "()" })
  vim.api.nvim_win_set_cursor(0, { row, col + 1 })

  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local encoding = client.offset_encoding or "utf-16"
  local params = vim.lsp.util.make_position_params(0, encoding)

  client:request("textDocument/signatureHelp", params, function(err, result)
    -- Se o usuário já digitou ou moveu o cursor enquanto esperava a resposta, não mexe
    if not contexto_ainda_valido(buf, row, col + 1, tick) then
      return
    end
    if err then return end

    if not result or not result.signatures or #result.signatures == 0 then
      if desfazer_se_sem_assinatura then
        vim.api.nvim_buf_set_text(buf, row - 1, col, row - 1, col + 2, { "" })
        vim.api.nvim_win_set_cursor(0, { row, col })
      end
      return
    end

    local tem_overloads = #result.signatures > 1
    local idx = (result.activeSignature or 0) + 1
    local sig = result.signatures[idx] or result.signatures[1]
    if not sig or not sig.parameters or #sig.parameters == 0 then
      -- Sem parâmetros explícitos: só sai dos `()` se não houver overloads e for `()`
      if not tem_overloads and sig and sig.label and sig.label:find("%(%s*%)") then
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
    elseif total_params == 0 and not tem_overloads then
      -- Função/classe sem argumentos e sem overloads: coloca o cursor depois de `()`
      vim.api.nvim_win_set_cursor(0, { row, col + 2 })
    end
  end, buf)
end

function M.setup(cmp, luasnip)
  local kinds = cmp.lsp.CompletionItemKind

  local tipos_funcoes = {
    [kinds.Function] = true,
    [kinds.Method] = true,
    [kinds.Constructor] = true,
  }

  local tipos_classes = {
    [kinds.Class] = true,
    [kinds.Struct] = true,
    [kinds.Interface] = true,
  }

  local tipos_verificar_hover = {
    [kinds.Variable] = true,
    [kinds.Constant] = true,
    [kinds.Field] = true,
    [kinds.Property] = true,
  }

  cmp.event:on("confirm_done", function(evt)
    local buf = vim.api.nvim_get_current_buf()
    if vim.bo[buf].filetype ~= "python" then return end
    if evt.commit_character then return end

    local entry = evt.entry
    if not entry or not entry.source or entry.source.name ~= "nvim_lsp" then return end

    local item = entry:get_completion_item()
    if not item or not item.kind then return end

    local eh_funcao = tipos_funcoes[item.kind]
    local eh_classe = tipos_classes[item.kind]
    local verificar_hover = tipos_verificar_hover[item.kind]
    if not eh_funcao and not eh_classe and not verificar_hover then return end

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
      if deve_ignorar_contexto(buf, row, col, line) then return end

      if eh_funcao or eh_classe then
        inserir_e_expandir(buf, client, luasnip, row, col, not eh_funcao)
        return
      end

      -- Variáveis/constantes/campos/propriedades: só insere `()` se o hover indicar
      -- que é chamável (ex.: lambda, Callable, partial, alias de classe).
      if not client:supports_method("textDocument/hover") then return end

      local tick = vim.api.nvim_buf_get_changedtick(buf)
      local encoding = client.offset_encoding or "utf-16"
      local hover_params = vim.lsp.util.make_position_params(0, encoding)
      hover_params.position.character = math.max(hover_params.position.character - 1, 0)

      client:request("textDocument/hover", hover_params, function(err, result)
        if err or not contexto_ainda_valido(buf, row, col, tick) then
          return
        end
        local bloco = texto_assinatura_hover(result)
        if eh_assinatura_chamavel(bloco) then
          inserir_e_expandir(buf, client, luasnip, row, col, true)
        end
      end, buf)
    end)
  end)
end

return M
