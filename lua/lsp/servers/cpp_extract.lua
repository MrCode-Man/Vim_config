-- Extração semântica de função / método para C e C++ (complementa o clangd no <leader>la).
--
-- O clangd 23 ainda não extrai trechos em C, recusa blocos que declaram uma variável
-- usada depois da seleção, e dentro de classes não oferece as duas escolhas ao mesmo tempo.
-- Este módulo combina:
--   1) Tree-sitter (c / cpp) para entender escopo, fluxo de controle, declarações,
--      referências, mutações, membros de classe/struct e shadowing.
--   2) clangd (hover / definition) para resolver tipos `auto`, identificar se `Foo::bar`
--      é classe ou namespace e localizar a declaração da classe em métodos out-of-line.
--   3) Menu unificado no <leader>la visual: mistura nossas ações com as do clangd
--      (ex.: Extract variable, quick fixes).
--
-- Dentro de método C++ (inline ou out-of-line) oferece:
--   - Extrair para método  (acessa `this` e membros privados direto; mantém static/const)
--   - Extrair para função  (fora da classe; passa membros usados por parâmetro para
--                           continuar compilando mesmo se forem privados)
-- Fora de classe/struct (e em C puro) oferece apenas:
--   - Extrair para função

local M = {}

local function filho_do_campo(no, nome)
  return no:field(nome)[1]
end

local function filhos_nomeados(no)
  local i, n = 0, no:named_child_count()
  return function()
    if i < n then
      local filho = no:named_child(i)
      i = i + 1
      return filho
    end
  end
end

local IDENT_VALIDO = "^[%a_][%w_]*$"

local TIPOS_ESCALARES = {
  bool = true,
  char = true,
  ["signed char"] = true,
  ["unsigned char"] = true,
  wchar_t = true,
  char8_t = true,
  char16_t = true,
  char32_t = true,
  short = true,
  ["short int"] = true,
  ["signed short"] = true,
  ["signed short int"] = true,
  ["unsigned short"] = true,
  ["unsigned short int"] = true,
  int = true,
  signed = true,
  ["signed int"] = true,
  unsigned = true,
  ["unsigned int"] = true,
  long = true,
  ["long int"] = true,
  ["signed long"] = true,
  ["signed long int"] = true,
  ["unsigned long"] = true,
  ["unsigned long int"] = true,
  ["long long"] = true,
  ["long long int"] = true,
  ["signed long long"] = true,
  ["signed long long int"] = true,
  ["unsigned long long"] = true,
  ["unsigned long long int"] = true,
  float = true,
  double = true,
  ["long double"] = true,
  size_t = true,
  ssize_t = true,
  ptrdiff_t = true,
  intptr_t = true,
  uintptr_t = true,
  int8_t = true,
  int16_t = true,
  int32_t = true,
  int64_t = true,
  uint8_t = true,
  uint16_t = true,
  uint32_t = true,
  uint64_t = true,
  ["std::size_t"] = true,
  ["std::ptrdiff_t"] = true,
  ["std::int8_t"] = true,
  ["std::int16_t"] = true,
  ["std::int32_t"] = true,
  ["std::int64_t"] = true,
  ["std::uint8_t"] = true,
  ["std::uint16_t"] = true,
  ["std::uint32_t"] = true,
  ["std::uint64_t"] = true,
}

local OPERADORES_ATRIBUICAO = {
  ["="] = true,
  ["+="] = true,
  ["-="] = true,
  ["*="] = true,
  ["/="] = true,
  ["%="] = true,
  ["&="] = true,
  ["|="] = true,
  ["^="] = true,
  ["<<="] = true,
  [">>="] = true,
}

local NOS_LOOP = {
  for_statement = true,
  for_range_loop = true,
  while_statement = true,
  do_statement = true,
}

local NOS_CONTROLE_BREAK = {
  for_statement = true,
  for_range_loop = true,
  while_statement = true,
  do_statement = true,
  switch_statement = true,
}

local NOS_IGNORAR_COMENTARIO = {
  comment = true,
}

local ARQ_HEADER_EXT = {
  h = true,
  hpp = true,
  hh = true,
  hxx = true,
  inl = true,
}

-- ---------------------------------------------------------------------------
-- Utilitários de texto e range
-- ---------------------------------------------------------------------------

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function normalizar_espacos(s)
  return trim((s:gsub("%s+", " ")))
end

local function e_header(path)
  local ext = path:match("%.([^./\\]+)$")
  return ext ~= nil and ARQ_HEADER_EXT[ext:lower()] == true
end

local function antes(r1, c1, r2, c2)
  return r1 < r2 or (r1 == r2 and c1 < c2)
end

local function antes_ou_igual(r1, c1, r2, c2)
  return r1 < r2 or (r1 == r2 and c1 <= c2)
end

local function range_contem(ar1, ac1, ar2, ac2, br1, bc1, br2, bc2)
  return antes_ou_igual(ar1, ac1, br1, bc1) and antes_ou_igual(br2, bc2, ar2, ac2)
end

local function ranges_se_tocam(ar1, ac1, ar2, ac2, br1, bc1, br2, bc2)
  return antes(ar1, ac1, br2, bc2) and antes(br1, bc1, ar2, ac2)
end

local function no_contem_no(pai, filho)
  local pr1, pc1, pr2, pc2 = pai:range()
  local fr1, fc1, fr2, fc2 = filho:range()
  return range_contem(pr1, pc1, pr2, pc2, fr1, fc1, fr2, fc2)
end

local function no_estritamente_dentro(externo, interno)
  return externo:id() ~= interno:id() and no_contem_no(externo, interno)
end

local function eh_no_ancestral(alvo, candidato)
  local cur = candidato
  while cur do
    if cur:id() == alvo:id() then
      return true
    end
    cur = cur:parent()
  end
  return false
end

local function obter_texto(no, fonte)
  if not no then
    return ""
  end
  return vim.treesitter.get_node_text(no, fonte) or ""
end

local function linhas_de_fonte(fonte)
  return vim.split(fonte, "\n", { plain = true })
end

local function pos_para_offset(linhas, row, col)
  local off = 0
  for i = 1, row do
    off = off + #(linhas[i] or "") + 1
  end
  return off + col
end

local function slice_fonte(linhas, sr, sc, er, ec)
  if sr == er then
    return (linhas[sr + 1] or ""):sub(sc + 1, ec)
  end
  local partes = { (linhas[sr + 1] or ""):sub(sc + 1) }
  for r = sr + 1, er - 1 do
    partes[#partes + 1] = linhas[r + 1] or ""
  end
  partes[#partes + 1] = (linhas[er + 1] or ""):sub(1, ec)
  return table.concat(partes, "\n")
end

-- Remove espaços em branco e quebras de linha nas pontas de (sr, sc, er, ec).
local function trim_range(linhas, sr, sc, er, ec)
  local max_row = #linhas - 1
  if sr > max_row then
    return nil
  end
  er = math.min(er, max_row)
  sc = math.max(0, math.min(sc, #(linhas[sr + 1] or "")))
  ec = math.max(0, math.min(ec, #(linhas[er + 1] or "")))

  while antes(sr, sc, er, ec) do
    local linha = linhas[sr + 1] or ""
    if sc >= #linha then
      sr, sc = sr + 1, 0
    elseif linha:sub(sc + 1, sc + 1):match("%s") then
      sc = sc + 1
    else
      break
    end
  end

  while antes(sr, sc, er, ec) do
    local linha = linhas[er + 1] or ""
    if ec <= 0 then
      er = er - 1
      ec = #(linhas[er + 1] or "")
    elseif linha:sub(ec, ec):match("%s") then
      ec = ec - 1
    else
      break
    end
  end

  if not antes(sr, sc, er, ec) then
    return nil
  end
  return { sr = sr, sc = sc, er = er, ec = ec }
end

local function avancar_utf8(linha, col)
  if col >= #linha then
    return #linha
  end
  local b = linha:byte(col + 1)
  local tam = 1
  if b >= 0xF0 then
    tam = 4
  elseif b >= 0xE0 then
    tam = 3
  elseif b >= 0xC0 then
    tam = 2
  end
  return math.min(#linha, col + tam)
end

-- Captura a seleção visual ativa em coordenadas 0-indexed (end exclusivo).
local function capturar_selecao_visual(bufnr)
  local mode = vim.fn.mode()
  if mode ~= "v" and mode ~= "V" then
    return nil, mode
  end
  local p1 = vim.fn.getpos("v")
  local p2 = vim.fn.getpos(".")
  local r1, c1 = p1[2] - 1, p1[3] - 1
  local r2, c2 = p2[2] - 1, p2[3] - 1
  if antes(r2, c2, r1, c1) then
    r1, c1, r2, c2 = r2, c2, r1, c1
  end
  local linhas = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  if mode == "V" then
    c1 = 0
    c2 = #(linhas[r2 + 1] or "")
  else
    c2 = avancar_utf8(linhas[r2 + 1] or "", c2)
  end
  return { sr = r1, sc = c1, er = r2, ec = c2 }, mode
end

local function indentacao_da_linha(linhas, row)
  local linha = linhas[row + 1] or ""
  return linha:match("^(%s*)") or ""
end

local function unidade_indentacao(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) and not vim.bo[bufnr].expandtab then
    return "\t"
  end
  local sw = (bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].shiftwidth) or 4
  if sw <= 0 then
    sw = 4
  end
  return string.rep(" ", sw)
end

local function dedentar_bloco(texto, base_indent)
  local linhas = vim.split(texto, "\n", { plain = true })
  -- Descobre a menor indentação entre linhas não vazias (ignorando a 1ª linha que
  -- pode já vir sem indentação por causa do trim_range).
  local min_ind = nil
  for i = 1, #linhas do
    local l = linhas[i]
    if l:match("%S") then
      local ind = l:match("^(%s*)") or ""
      local prefix = (i == 1 and #ind == 0 and #base_indent > 0) and base_indent or ind
      if not min_ind or #prefix < min_ind then
        min_ind = #prefix
      end
    end
  end
  min_ind = min_ind or 0

  for i = 1, #linhas do
    local l = linhas[i]
    if not l:match("%S") then
      linhas[i] = ""
    elseif i == 1 then
      local ind = l:match("^(%s*)") or ""
      if #ind >= min_ind then
        linhas[i] = l:sub(min_ind + 1)
      end
    else
      local ind = l:match("^(%s*)") or ""
      linhas[i] = l:sub(math.min(#ind, min_ind) + 1)
    end
  end
  return table.concat(linhas, "\n")
end

local function reindentar_bloco(texto, nova_indent)
  local linhas = vim.split(texto, "\n", { plain = true })
  for i = 1, #linhas do
    if linhas[i]:match("%S") then
      linhas[i] = nova_indent .. linhas[i]
    else
      linhas[i] = ""
    end
  end
  return table.concat(linhas, "\n")
end

-- ---------------------------------------------------------------------------
-- Análise de tipos e declaradores C/C++
-- ---------------------------------------------------------------------------

local function eh_tipo_escalar(tipo_str)
  local limpo = normalizar_espacos(tipo_str)
  limpo = limpo:gsub("^const%s+", ""):gsub("%s+const$", "")
  limpo = limpo:gsub("^volatile%s+", ""):gsub("%s+volatile$", "")
  limpo = normalizar_espacos(limpo)
  if TIPOS_ESCALARES[limpo] then
    return true
  end
  if limpo:find("*", 1, true) and not limpo:find("&", 1, true) then
    return true
  end
  return false
end

local function eh_tipo_const(tipo_info)
  if tipo_info.is_const then
    return true
  end
  local t = normalizar_espacos(tipo_info.base_type or "")
  -- `const T` ou `T const`, mas não `const T*` (ponteiro para const não é ponteiro const).
  if tipo_info.stars == 0 then
    if t:match("^const%s") or t:match("%sconst$") or t == "const" then
      return true
    end
  end
  return false
end

local function tem_auto(tipo_str)
  local t = normalizar_espacos(tipo_str or "")
  return t:match("%f[%w_]auto%f[^%w_]") ~= nil
end

local function remover_const_valor(tipo_str)
  local t = normalizar_espacos(tipo_str or "")
  -- Remove apenas const de topo (não em `const T*` nem `const T&`).
  if t:find("[*&]") then
    return t
  end
  t = t:gsub("^const%s+", "")
  t = t:gsub("%s+const$", "")
  return normalizar_espacos(t)
end

-- Constrói o texto completo do tipo a partir do `base_type` + sufixos de declarador.
local function montar_tipo(info)
  local base = normalizar_espacos(info.base_type or "auto")
  local partes = { base }
  if info.stars and info.stars > 0 then
    partes[#partes + 1] = string.rep("*", info.stars)
  end
  if info.ptr_const then
    partes[#partes + 1] = " const"
  end
  if info.ref_kind then
    partes[#partes + 1] = info.ref_kind
  end
  return table.concat(partes, "")
end

-- Constrói declaração `tipo nome` (tratando arrays como `int arr[10]`).
local function formatar_declaracao(tipo_str, nome, array_dims)
  if array_dims and array_dims ~= "" then
    return string.format("%s %s%s", tipo_str, nome, array_dims)
  end
  return string.format("%s %s", tipo_str, nome)
end

-- Extrai (identifier_node, name, stars, ref_kind, array_dims, ptr_const) de um declarador.
local function desembrulhar_declarador(decl, fonte)
  local stars = 0
  local ptr_const = false
  local ref_kind = nil
  local array_dims = ""
  local cur = decl
  while cur do
    local t = cur:type()
    if t == "init_declarator" then
      cur = filho_do_campo(cur, "declarator")
    elseif t == "pointer_declarator" then
      stars = stars + 1
      for filho in cur:iter_children() do
        if filho:type() == "type_qualifier" and obter_texto(filho, fonte) == "const" then
          ptr_const = true
        end
      end
      cur = filho_do_campo(cur, "declarator")
    elseif t == "reference_declarator" then
      local txt = obter_texto(cur, fonte)
      ref_kind = txt:sub(1, 2) == "&&" and "&&" or "&"
      local proximo = nil
      for filho in cur:iter_children() do
        local ft = filho:type()
        if ft ~= "&" and ft ~= "&&" then
          proximo = filho
          break
        end
      end
      cur = proximo
    elseif t == "array_declarator" then
      local tam = filho_do_campo(cur, "size")
      array_dims = "[" .. (tam and obter_texto(tam, fonte) or "") .. "]" .. array_dims
      cur = filho_do_campo(cur, "declarator")
    elseif t == "parenthesized_declarator" then
      local proximo = nil
      for filho in cur:iter_children() do
        if filho:named() then
          proximo = filho
          break
        end
      end
      cur = proximo
    elseif t == "function_declarator" then
      -- Ponteiro para função: raro; retorna nil para não quebrar.
      return nil
    elseif t == "identifier" or t == "field_identifier" then
      return {
        ident_node = cur,
        name = obter_texto(cur, fonte),
        stars = stars,
        ptr_const = ptr_const,
        ref_kind = ref_kind,
        array_dims = array_dims,
      }
    else
      return nil
    end
  end
  return nil
end

local function extrair_qualificadores_e_tipo(decl_node, fonte)
  local tipo_node = filho_do_campo(decl_node, "type")
  if not tipo_node then
    return "auto", false, false
  end
  local tipo_txt = normalizar_espacos(obter_texto(tipo_node, fonte))
  local is_const = false
  local is_static = false
  for filho in decl_node:iter_children() do
    local ft = filho:type()
    if ft == "type_qualifier" then
      local q = obter_texto(filho, fonte)
      if q == "const" or q == "constexpr" then
        is_const = true
      elseif q == "volatile" then
        tipo_txt = "volatile " .. tipo_txt
      end
    elseif ft == "storage_class_specifier" then
      if obter_texto(filho, fonte) == "static" then
        is_static = true
      end
    end
  end
  if is_const and not tipo_txt:match("^const%s") and not tipo_txt:match("%sconst$") then
    tipo_txt = "const " .. tipo_txt
  end
  return tipo_txt, is_const, is_static
end

-- Coleta todas as variáveis declaradas por um nó `declaration` ou `parameter_declaration`.
local function variaveis_de_declaracao(decl_node, fonte, kind)
  local lista = {}
  local base_type, is_const, is_static = extrair_qualificadores_e_tipo(decl_node, fonte)

  if decl_node:type() == "parameter_declaration" then
    local decl = filho_do_campo(decl_node, "declarator")
    local info = decl and desembrulhar_declarador(decl, fonte)
    if info then
      info.base_type = base_type
      info.is_const = (info.stars > 0) and info.ptr_const or is_const
      info.is_static = false
      info.kind = "param"
      info.decl_node = decl_node
      info.type_str = montar_tipo(info)
      lista[#lista + 1] = info
    end
    return lista
  end

  -- `declaration` (pode ter múltiplos declaradores: `int a = 1, *b = &a;`)
  for _, decl in ipairs(decl_node:field("declarator")) do
    local info = desembrulhar_declarador(decl, fonte)
    if info then
      info.base_type = base_type
      info.is_const = (info.stars > 0) and info.ptr_const or is_const
      info.is_static = is_static
      info.kind = kind or "local"
      info.decl_node = decl_node
      info.init_node = (decl:type() == "init_declarator") and filho_do_campo(decl, "value") or nil
      info.type_str = montar_tipo(info)
      lista[#lista + 1] = info
    end
  end
  return lista
end

-- Variável declarada em `for (const auto& x : container)`.
local function variavel_de_for_range(loop_node, fonte)
  local decl = filho_do_campo(loop_node, "declarator")
  if not decl then
    return nil
  end
  local base_type, is_const = extrair_qualificadores_e_tipo(loop_node, fonte)
  local info = desembrulhar_declarador(decl, fonte)
  if not info then
    return nil
  end
  info.base_type = base_type
  info.is_const = (info.stars > 0) and info.ptr_const or is_const
  info.is_static = false
  info.kind = "local"
  info.decl_node = loop_node
  info.type_str = montar_tipo(info)
  return info
end

local function extrair_func_declarator(fn_node)
  local cur = filho_do_campo(fn_node, "declarator")
  while cur do
    local t = cur:type()
    if t == "function_declarator" then
      return cur
    elseif t == "pointer_declarator" or t == "reference_declarator" or t == "parenthesized_declarator" then
      local proximo = filho_do_campo(cur, "declarator")
      if not proximo then
        for filho in cur:iter_children() do
          if filho:named() and filho:type() ~= "type_qualifier" then
            proximo = filho
            break
          end
        end
      end
      cur = proximo
    else
      return nil
    end
  end
  return nil
end

local function extrair_tipo_retorno_funcao(fn_node, fonte)
  local partes = {}
  local type_node = filho_do_campo(fn_node, "type")
  if not type_node then
    return "void"
  end
  for filho in fn_node:iter_children() do
    local ft = filho:type()
    if ft == "type_qualifier" then
      partes[#partes + 1] = obter_texto(filho, fonte)
    elseif filho:id() == type_node:id() then
      partes[#partes + 1] = obter_texto(filho, fonte)
      break
    end
  end
  local stars = 0
  local ref_kind = nil
  local cur = filho_do_campo(fn_node, "declarator")
  while cur do
    local t = cur:type()
    if t == "pointer_declarator" then
      stars = stars + 1
      cur = filho_do_campo(cur, "declarator")
    elseif t == "reference_declarator" then
      local txt = obter_texto(cur, fonte)
      ref_kind = txt:sub(1, 2) == "&&" and "&&" or "&"
      local proximo = nil
      for filho in cur:iter_children() do
        if filho:type() ~= "&" and filho:type() ~= "&&" then
          proximo = filho
          break
        end
      end
      cur = proximo
    elseif t == "parenthesized_declarator" then
      local proximo = nil
      for filho in cur:iter_children() do
        if filho:named() then
          proximo = filho
          break
        end
      end
      cur = proximo
    else
      break
    end
  end
  local ret = normalizar_espacos(table.concat(partes, " "))
  if stars > 0 then
    ret = ret .. string.rep("*", stars)
  end
  if ref_kind then
    ret = ret .. ref_kind
  end
  return ret
end

local function info_qualificadores_funcao(fn_node, func_decl, fonte)
  local is_static = false
  local is_const = false
  local is_volatile = false
  for filho in fn_node:iter_children() do
    if filho:type() == "storage_class_specifier" and obter_texto(filho, fonte) == "static" then
      is_static = true
    end
  end
  if func_decl then
    for filho in func_decl:iter_children() do
      if filho:type() == "type_qualifier" then
        local q = obter_texto(filho, fonte)
        if q == "const" then
          is_const = true
        elseif q == "volatile" then
          is_volatile = true
        end
      end
    end
  end
  return is_static, is_const, is_volatile
end

local function template_header_de(no, fonte)
  local pai = no and no:parent()
  if pai and pai:type() == "template_declaration" then
    local params = filho_do_campo(pai, "parameters")
    if params then
      return "template " .. normalizar_espacos(obter_texto(params, fonte)), pai
    end
  end
  return nil, no
end

-- ---------------------------------------------------------------------------
-- Descoberta de classe / struct / escopo envolvente
-- ---------------------------------------------------------------------------

local function ultimo_acesso_em_classe(class_node, fonte)
  local default_access = (class_node:type() == "struct_specifier") and "public" or "private"
  local body = filho_do_campo(class_node, "body")
  if not body then
    return default_access
  end
  local atual = default_access
  for filho in filhos_nomeados(body) do
    if filho:type() == "access_specifier" then
      local kw = obter_texto(filho, fonte):match("^(%a+)")
      if kw == "public" or kw == "protected" or kw == "private" then
        atual = kw
      end
    end
  end
  return atual
end

-- Procura no AST uma definição `class Foo { ... }` ou `struct Foo { ... }`.
local function encontrar_classe_no_ast(root, fonte, class_name)
  local function buscar(no)
    local t = no:type()
    if (t == "class_specifier" or t == "struct_specifier") and filho_do_campo(no, "body") then
      local name_node = filho_do_campo(no, "name")
      if name_node and obter_texto(name_node, fonte) == class_name then
        return no
      end
    end
    for filho in filhos_nomeados(no) do
      local achado = buscar(filho)
      if achado then
        return achado
      end
    end
    return nil
  end
  return buscar(root)
end

-- Coleta campos e métodos declarados diretamente dentro de `class_node`.
local function coletar_membros_classe(class_node, fonte)
  local campos = {}
  local metodos = {}
  local body = class_node and filho_do_campo(class_node, "body")
  if not body then
    return campos, metodos
  end

  local access = (class_node:type() == "struct_specifier") and "public" or "private"
  for filho in filhos_nomeados(body) do
    local t = filho:type()
    if t == "access_specifier" then
      local kw = obter_texto(filho, fonte):match("^(%a+)")
      if kw == "public" or kw == "protected" or kw == "private" then
        access = kw
      end
    elseif t == "field_declaration" then
      local func_decl = nil
      for _, decl in ipairs(filho:field("declarator")) do
        if decl:type() == "function_declarator" then
          func_decl = decl
          break
        elseif decl:type() == "pointer_declarator" or decl:type() == "reference_declarator" then
          local inner = filho_do_campo(decl, "declarator")
          if inner and inner:type() == "function_declarator" then
            func_decl = inner
            break
          end
        end
      end
      if func_decl then
        local name_node = filho_do_campo(func_decl, "declarator")
        local mname = name_node and obter_texto(name_node, fonte)
        local is_static, is_const = info_qualificadores_funcao(filho, func_decl, fonte)
        if mname then
          metodos[mname] = { name = mname, is_static = is_static, is_const = is_const, access = access }
        end
      else
        local base_type, is_const, is_static = extrair_qualificadores_e_tipo(filho, fonte)
        for _, decl in ipairs(filho:field("declarator")) do
          local info = desembrulhar_declarador(decl, fonte)
          if info then
            info.base_type = base_type
            info.is_const = (info.stars > 0) and info.ptr_const or is_const
            info.is_static = is_static
            info.kind = "member"
            info.access = access
            info.decl_node = filho
            info.type_str = montar_tipo(info)
            campos[info.name] = info
          end
        end
      end
    elseif t == "function_definition" then
      local func_decl = extrair_func_declarator(filho)
      local name_node = func_decl and filho_do_campo(func_decl, "declarator")
      local mname = name_node and obter_texto(name_node, fonte)
      local is_static, is_const = info_qualificadores_funcao(filho, func_decl, fonte)
      if mname then
        metodos[mname] = { name = mname, is_static = is_static, is_const = is_const, access = access }
      end
    end
  end

  return campos, metodos
end

local function extrair_scope_de_qualified(qid, fonte)
  local scope_node = filho_do_campo(qid, "scope")
  if not scope_node then
    return nil, nil, nil
  end
  local scope_txt = normalizar_espacos(obter_texto(scope_node, fonte))
  -- Último componente do scope (sem argumentos de template).
  local ultimo_node = scope_node
  while ultimo_node and ultimo_node:type() == "qualified_identifier" do
    ultimo_node = filho_do_campo(ultimo_node, "name")
  end
  if ultimo_node and ultimo_node:type() == "template_type" then
    ultimo_node = filho_do_campo(ultimo_node, "name")
  end
  local bare = ultimo_node and obter_texto(ultimo_node, fonte) or scope_txt:match("([%a_][%w_]*)%s*$")
  return scope_txt, bare, ultimo_node
end

-- Encontra a função envolvente e informações de classe (se houver).
local function encontrar_contexto(root, fonte, sel, is_cpp)
  local sr, sc, er, ec = sel.sr, sel.sc, sel.er, sel.ec
  local dec_er, dec_ec = er, ec
  local linhas = linhas_de_fonte(fonte)
  if ec == 0 and er > sr then
    dec_er = er - 1
    dec_ec = #(linhas[dec_er + 1] or "")
  end
  local no = root:named_descendant_for_range(sr, sc, dec_er, dec_ec)
  if not no then
    return nil
  end

  local fn_node = nil
  local cur = no
  while cur do
    if cur:type() == "function_definition" then
      local body = filho_do_campo(cur, "body")
      if body and no_estritamente_dentro(body, no) or (body and body:id() == no:id()) then
        fn_node = cur
        break
      end
    end
    cur = cur:parent()
  end

  if not fn_node then
    return nil
  end

  local func_decl = extrair_func_declarator(fn_node)
  local is_static, is_const, is_volatile = info_qualificadores_funcao(fn_node, func_decl, fonte)
  local return_type = extrair_tipo_retorno_funcao(fn_node, fonte)
  local fn_tmpl, fn_anchor = template_header_de(fn_node, fonte)

  local class_info = nil
  if is_cpp then
    -- Caso 1: método definido INLINE dentro de class/struct
    local classe_interna = nil
    local classe_externa = nil
    local anc = fn_node:parent()
    while anc do
      if anc:type() == "class_specifier" or anc:type() == "struct_specifier" then
        if not classe_interna then
          classe_interna = anc
        end
        classe_externa = anc
      end
      anc = anc:parent()
    end

    if classe_interna then
      local name_node = filho_do_campo(classe_interna, "name")
      local cname = name_node and obter_texto(name_node, fonte) or nil
      local tmpl, outer_anchor = template_header_de(classe_externa, fonte)
      local campos, metodos = coletar_membros_classe(classe_interna, fonte)
      class_info = {
        inline_method = true,
        class_node = classe_interna,
        class_name = cname,
        scope_text = cname,
        class_kind = (classe_interna:type() == "struct_specifier") and "struct" or "class",
        outer_anchor = outer_anchor,
        template_header = tmpl,
        is_static = is_static,
        is_const = is_const,
        is_volatile = is_volatile,
        fields = campos,
        methods = metodos,
        needs_resolve = false,
      }
    elseif func_decl then
      -- Caso 2: método definido OUT-OF-LINE (`Ret Foo::bar()`)
      local name_node = filho_do_campo(func_decl, "declarator")
      if name_node and name_node:type() == "qualified_identifier" then
        local scope_txt, bare_name, scope_ident_node = extrair_scope_de_qualified(name_node, fonte)
        if scope_txt and bare_name then
          local cnode = encontrar_classe_no_ast(root, fonte, bare_name)
          local campos, metodos = {}, {}
          if cnode then
            campos, metodos = coletar_membros_classe(cnode, fonte)
            local method_bare = obter_texto(filho_do_campo(name_node, "name"), fonte)
            if metodos[method_bare] and metodos[method_bare].is_static then
              is_static = true
            end
          end
          class_info = {
            inline_method = false,
            class_node = cnode,
            class_name = bare_name,
            scope_text = scope_txt,
            scope_ident_node = scope_ident_node,
            class_kind = cnode and ((cnode:type() == "struct_specifier") and "struct" or "class") or "class",
            outer_anchor = fn_anchor,
            template_header = fn_tmpl,
            is_static = is_static,
            is_const = is_const,
            is_volatile = is_volatile,
            fields = campos,
            methods = metodos,
            -- Se a classe não está neste arquivo, precisamos confirmar via clangd se é class ou namespace.
            needs_resolve = (cnode == nil),
          }
        end
      end
    end
  end

  return {
    fn_node = fn_node,
    fn_anchor = fn_anchor,
    fn_template_header = fn_tmpl,
    fn_body = filho_do_campo(fn_node, "body"),
    func_decl = func_decl,
    return_type = return_type,
    is_static = is_static,
    is_const = is_const,
    is_volatile = is_volatile,
    is_cpp = is_cpp,
    class_info = class_info,
    selection_node = no,
  }
end

-- ---------------------------------------------------------------------------
-- Classificação da seleção: instruções vs. expressão
-- ---------------------------------------------------------------------------

local function eh_statement(no)
  local t = no:type()
  if NOS_IGNORAR_COMENTARIO[t] then
    return false
  end
  return t:match("_statement$") ~= nil
    or t == "declaration"
    or t == "for_range_loop"
    or t == "return_statement"
    or t == "type_definition"
    or t == "alias_declaration"
end

local function classificar_selecao(ctx, sel, linhas)
  local sr, sc, er, ec = sel.sr, sel.sc, sel.er, sel.ec
  local no = ctx.selection_node

  -- Caso 1: seleção de um ou mais statements dentro de um compound_statement
  local bloco = no
  if bloco:type() ~= "compound_statement" then
    bloco = bloco:parent()
    while bloco and bloco:type() ~= "compound_statement" do
      bloco = bloco:parent()
    end
  end

  if bloco and no_contem_no(ctx.fn_body, bloco) then
    -- Verifica se a seleção corresponde a statements completos filhos diretos de `bloco`.
    local stmts = {}
    local primeiro_idx, ultimo_idx = nil, nil
    local todos_filhos = {}
    for filho in filhos_nomeados(bloco) do
      todos_filhos[#todos_filhos + 1] = filho
    end

    -- Se o usuário selecionou exatamente um compound_statement `{ ... }`, extrai seu interior.
    local selecionado_texto = slice_fonte(linhas, sr, sc, er, ec)
    if no:type() == "compound_statement" and no:id() ~= ctx.fn_body:id() then
      local nr1, nc1, nr2, nc2 = no:range()
      if nr1 == sr and nc1 == sc and nr2 == er and nc2 == ec then
        local internos = {}
        for filho in filhos_nomeados(no) do
          if not NOS_IGNORAR_COMENTARIO[filho:type()] then
            internos[#internos + 1] = filho
          end
        end
        if #internos > 0 then
          return {
            kind = "statements",
            block = no,
            stmts = internos,
            replace_range = { sr = sr, sc = sc, er = er, ec = ec },
            call_indent = indentacao_da_linha(linhas, sr),
            body_text_raw = slice_fonte(linhas, (internos[1]:range()), select(2, internos[1]:range()), select(3, internos[#internos]:range()), select(4, internos[#internos]:range())),
            first_stmt_indent = indentacao_da_linha(linhas, (internos[1]:range())),
            inner_block = true,
          }
        end
      end
    end

    for i, filho in ipairs(todos_filhos) do
      if not NOS_IGNORAR_COMENTARIO[filho:type()] then
        local fr1, fc1, fr2, fc2 = filho:range()
        if ranges_se_tocam(sr, sc, er, ec, fr1, fc1, fr2, fc2) then
          if not primeiro_idx then
            primeiro_idx = i
          end
          ultimo_idx = i
        end
      end
    end

    if primeiro_idx and ultimo_idx then
      local prim = todos_filhos[primeiro_idx]
      local ult = todos_filhos[ultimo_idx]
      local pr1, pc1 = prim:range()
      local _, _, ur2, uc2 = ult:range()
      -- Confere se a seleção cobre o primeiro e o último statement inteiros
      -- (não deixa só metade de um `if` ou `x +` selecionado).
      local cobre_inicio = antes_ou_igual(sr, sc, pr1, pc1)
      local cobre_fim = antes_ou_igual(ur2, uc2, er, ec)
      if cobre_inicio and cobre_fim then
        -- Inclui comentários que estiverem entre o primeiro e o último statement.
        for i = primeiro_idx, ultimo_idx do
          local f = todos_filhos[i]
          if eh_statement(f) or NOS_IGNORAR_COMENTARIO[f:type()] then
            stmts[#stmts + 1] = f
          else
            stmts = nil
            break
          end
        end
        if stmts and #stmts > 0 then
          local tem_stmt_real = false
          for _, s in ipairs(stmts) do
            if not NOS_IGNORAR_COMENTARIO[s:type()] then
              tem_stmt_real = true
              break
            end
          end
          if tem_stmt_real then
            return {
              kind = "statements",
              block = bloco,
              stmts = stmts,
              replace_range = { sr = pr1, sc = pc1, er = ur2, ec = uc2 },
              call_indent = indentacao_da_linha(linhas, pr1),
              body_text_raw = slice_fonte(linhas, pr1, pc1, ur2, uc2),
              first_stmt_indent = indentacao_da_linha(linhas, pr1),
            }
          end
        end
      end
    end
  end

  -- Caso 2: expressão única (ex.: `a + b * c`, `obj.calc(x)`)
  local expr = no
  -- Evita extrair declarador, nome de tipo ou lado esquerdo de atribuição.
  if expr:type() == "expression_statement" then
    local child = expr:named_child(0)
    if child then
      expr = child
    end
  end

  local expr_type = expr:type()
  local eh_expr = expr_type:match("_expression$") ~= nil
    or expr_type:match("_literal$") ~= nil
    or expr_type == "identifier"
    or expr_type == "field_expression"
    or expr_type == "subscript_expression"
    or expr_type == "call_expression"
    or expr_type == "qualified_identifier"
    or expr_type == "this"
    or expr_type == "true"
    or expr_type == "false"
    or expr_type == "null"

  if eh_expr and no_contem_no(ctx.fn_body, expr) then
    local pai = expr:parent()
    if pai then
      -- Não extrair LHS de atribuição nem nome em declaração.
      if pai:type() == "assignment_expression" then
        local left = filho_do_campo(pai, "left")
        if left and left:id() == expr:id() then
          return nil, "Não é possível extrair o lado esquerdo de uma atribuição"
        end
      end
      if pai:type() == "init_declarator" then
        local d = filho_do_campo(pai, "declarator")
        if d and d:id() == expr:id() then
          return nil, "Não é possível extrair o nome de uma variável em declaração"
        end
      end
      if pai:type() == "field_expression" then
        local f = filho_do_campo(pai, "field")
        if f and f:id() == expr:id() then
          return nil, "Não é possível extrair o nome de um campo"
        end
      end
      if pai:type() == "call_expression" then
        local fn_child = filho_do_campo(pai, "function")
        if fn_child and fn_child:id() == expr:id() and expr_type == "identifier" then
          return nil, "Não é possível extrair apenas o nome da função chamada"
        end
      end
    end

    local er1, ec1, er2, ec2 = expr:range()
    local txt = trim(slice_fonte(linhas, er1, ec1, er2, ec2))
    if txt ~= "" then
      return {
        kind = "expression",
        block = bloco or ctx.fn_body,
        expr = expr,
        stmts = { expr },
        replace_range = { sr = er1, sc = ec1, er = er2, ec = ec2 },
        call_indent = indentacao_da_linha(linhas, er1),
        body_text_raw = txt,
        first_stmt_indent = "",
      }
    end
  end

  return nil, "Selecione uma ou mais instruções completas ou uma expressão válida"
end

-- ---------------------------------------------------------------------------
-- Validação de fluxo de controle (return, break, continue, goto)
-- ---------------------------------------------------------------------------

local function caminho_sempre_retorna(no)
  if not no then
    return false
  end
  local t = no:type()
  if t == "return_statement" or t == "throw_statement" then
    return true
  elseif t == "compound_statement" then
    local ult = nil
    for filho in filhos_nomeados(no) do
      if not NOS_IGNORAR_COMENTARIO[filho:type()] then
        ult = filho
      end
    end
    return ult ~= nil and caminho_sempre_retorna(ult)
  elseif t == "if_statement" then
    local cons = filho_do_campo(no, "consequence")
    local alt = filho_do_campo(no, "alternative")
    if not alt then
      return false
    end
    -- `else_clause` envolve a instrução alternativa.
    local alt_body = alt
    if alt:type() == "else_clause" then
      alt_body = alt:named_child(0)
    end
    return caminho_sempre_retorna(cons) and caminho_sempre_retorna(alt_body)
  end
  return false
end

local function validar_fluxo_controle(sel_info)
  if sel_info.kind == "expression" then
    return { has_return = false, always_returns = false }, nil
  end

  local tem_return = false
  local erro = nil

  local function esta_em_alvo_interno(no, tabela_alvos)
    local anc = no:parent()
    while anc do
      if tabela_alvos[anc:type()] then
        for _, s in ipairs(sel_info.stmts) do
          if eh_no_ancestral(s, anc) then
            return true
          end
        end
        return false
      end
      for _, s in ipairs(sel_info.stmts) do
        if anc:id() == s:id() then
          return false
        end
      end
      anc = anc:parent()
    end
    return false
  end

  local function visitar(no)
    if erro then
      return
    end
    local t = no:type()
    -- Não entra em lambdas internas: return/break lá pertencem à lambda.
    if t == "lambda_expression" then
      return
    end
    if t == "return_statement" then
      tem_return = true
    elseif t == "break_statement" then
      if not esta_em_alvo_interno(no, NOS_CONTROLE_BREAK) then
        erro = "A seleção contém 'break' que sai para fora do bloco selecionado"
        return
      end
    elseif t == "continue_statement" then
      if not esta_em_alvo_interno(no, NOS_LOOP) then
        erro = "A seleção contém 'continue' que sai para fora do bloco selecionado"
        return
      end
    elseif t == "goto_statement" then
      erro = "A seleção contém 'goto', não suportado na extração automática"
      return
    end
    for filho in filhos_nomeados(no) do
      visitar(filho)
    end
  end

  for _, s in ipairs(sel_info.stmts) do
    visitar(s)
    if erro then
      return nil, erro
    end
  end

  local ultimo_stmt = nil
  for i = #sel_info.stmts, 1, -1 do
    if not NOS_IGNORAR_COMENTARIO[sel_info.stmts[i]:type()] then
      ultimo_stmt = sel_info.stmts[i]
      break
    end
  end
  local sempre_retorna = ultimo_stmt ~= nil and caminho_sempre_retorna(ultimo_stmt)

  if tem_return and not sempre_retorna then
    return nil, "A seleção contém 'return' condicional (early return); selecione o bloco completo que retorna ou remova o return"
  end

  return { has_return = tem_return, always_returns = sempre_retorna }, nil
end

-- ---------------------------------------------------------------------------
-- Coleta de escopo (variáveis visíveis antes, declaradas dentro, usadas depois)
-- ---------------------------------------------------------------------------

local function coletar_variaveis_visiveis(ctx, sel_info, fonte)
  local vars = {}
  local ordem = {}
  local sel_sr, sel_sc = sel_info.replace_range.sr, sel_info.replace_range.sc

  local function registrar(info)
    if not vars[info.name] then
      ordem[#ordem + 1] = info.name
    end
    vars[info.name] = info
  end

  -- 1) Parâmetros da função envolvente.
  if ctx.func_decl then
    local params = filho_do_campo(ctx.func_decl, "parameters")
    if params then
      for filho in filhos_nomeados(params) do
        if filho:type() == "parameter_declaration" then
          for _, info in ipairs(variaveis_de_declaracao(filho, fonte, "param")) do
            registrar(info)
          end
        end
      end
    end
  end

  -- 2) Caminha dos blocos mais externos até o bloco da seleção (para respeitar shadowing).
  local cadeia = {}
  local anc = sel_info.block
  while anc do
    cadeia[#cadeia + 1] = anc
    if anc:id() == ctx.fn_body:id() then
      break
    end
    anc = anc:parent()
  end

  for idx = #cadeia, 1, -1 do
    local no = cadeia[idx]
    local t = no:type()
    if t == "lambda_expression" then
      local decl = filho_do_campo(no, "declarator")
      if decl then
        local params = filho_do_campo(decl, "parameters")
        if params then
          for filho in filhos_nomeados(params) do
            if filho:type() == "parameter_declaration" then
              for _, info in ipairs(variaveis_de_declaracao(filho, fonte, "param")) do
                registrar(info)
              end
            end
          end
        end
      end
    elseif t == "for_statement" then
      local init = filho_do_campo(no, "initializer")
      if init and init:type() == "declaration" then
        for _, info in ipairs(variaveis_de_declaracao(init, fonte, "local")) do
          registrar(info)
        end
      end
    elseif t == "for_range_loop" then
      local info = variavel_de_for_range(no, fonte)
      if info then
        registrar(info)
      end
    elseif t == "catch_clause" then
      local params = filho_do_campo(no, "parameters")
      if params then
        for filho in filhos_nomeados(params) do
          if filho:type() == "parameter_declaration" then
            for _, info in ipairs(variaveis_de_declaracao(filho, fonte, "local")) do
              registrar(info)
            end
          end
        end
      end
    elseif t == "if_statement" then
      local init = filho_do_campo(no, "initializer")
      if init and init:type() == "declaration" then
        for _, info in ipairs(variaveis_de_declaracao(init, fonte, "local")) do
          registrar(info)
        end
      end
    elseif t == "compound_statement" then
      for filho in filhos_nomeados(no) do
        local fr1, fc1 = filho:range()
        if not antes(fr1, fc1, sel_sr, sel_sc) then
          break
        end
        if filho:type() == "declaration" then
          for _, info in ipairs(variaveis_de_declaracao(filho, fonte, "local")) do
            registrar(info)
          end
        end
      end
    end
  end

  return vars, ordem
end

-- Analisa referências, declarações internas, mutações e usos de `this`/membros dentro da seleção.
local function analisar_selecao(ctx, sel_info, visible_vars, fonte)
  local declaradas_topo = {}
  local ordem_decl_topo = {}
  local inputs = {} -- name -> { info, modified, refs = { {node, ...} } }
  local ordem_inputs = {}
  local member_refs = {} -- name -> { info, modified, refs = { ... }, bare_refs = {}, this_refs = {} }
  local ordem_member_refs = {}
  local unknown_refs = {} -- name -> { ident_node, modified, refs = { ... } }
  local method_calls = {} -- name -> { node }
  local uses_this_raw = false -- usa `this` diretamente (ex.: `return this;` ou `foo(this)`)
  local uses_this = false

  local class_fields = (ctx.class_info and ctx.class_info.fields) or {}
  local class_methods = (ctx.class_info and ctx.class_info.methods) or {}

  -- Pilha de variáveis sombreadas (declaradas dentro da própria seleção).
  local escopos_sombreados = { {} }

  local function esta_sombreada(nome)
    for i = #escopos_sombreados, 1, -1 do
      if escopos_sombreados[i][nome] then
        return true
      end
    end
    return false
  end

  local function registrar_input(nome, ident_node, mod)
    if not inputs[nome] then
      inputs[nome] = {
        info = visible_vars[nome],
        modified = false,
        refs = {},
      }
      ordem_inputs[#ordem_inputs + 1] = nome
    end
    if mod then
      inputs[nome].modified = true
    end
    inputs[nome].refs[#inputs[nome].refs + 1] = ident_node
  end

  local function registrar_membro(nome, ref_node, mod, is_this_field)
    if not member_refs[nome] then
      member_refs[nome] = {
        info = class_fields[nome],
        modified = false,
        refs = {},
      }
      ordem_member_refs[#ordem_member_refs + 1] = nome
    end
    if mod then
      member_refs[nome].modified = true
    end
    member_refs[nome].refs[#member_refs[nome].refs + 1] = { node = ref_node, is_this_field = is_this_field }
  end

  local function registrar_desconhecido(nome, ident_node, mod)
    if not unknown_refs[nome] then
      unknown_refs[nome] = {
        name = nome,
        node = ident_node,
        modified = false,
        refs = {},
      }
    end
    if mod then
      unknown_refs[nome].modified = true
    end
    unknown_refs[nome].refs[#unknown_refs[nome].refs + 1] = ident_node
  end

  -- Verifica se um nó está sendo modificado (atribuição, ++/--, &x, método não-const).
  local function contexto_mutacao(no, eh_obj_campo)
    local cur = no
    local pai = cur:parent()
    while pai and pai:type() == "parenthesized_expression" do
      cur = pai
      pai = cur:parent()
    end
    if not pai then
      return false
    end
    local pt = pai:type()
    if pt == "assignment_expression" then
      local left = filho_do_campo(pai, "left")
      local op = filho_do_campo(pai, "operator")
      if left and left:id() == cur:id() and (not op or OPERADORES_ATRIBUICAO[obter_texto(op, fonte)]) then
        return true
      end
    elseif pt == "update_expression" then
      return true
    elseif pt == "pointer_expression" then
      local op = filho_do_campo(pai, "operator")
      if op and obter_texto(op, fonte) == "&" and not eh_obj_campo then
        return true
      end
    elseif pt == "field_expression" then
      local arg = filho_do_campo(pai, "argument")
      local op = filho_do_campo(pai, "operator")
      if arg and arg:id() == cur:id() then
        local op_txt = op and obter_texto(op, fonte) or "."
        if op_txt == "." then
          -- `obj.field = ...` ou `obj.method(...)` pode mutar `obj`.
          local avo = pai:parent()
          if avo and avo:type() == "call_expression" then
            local fn_child = filho_do_campo(avo, "function")
            if fn_child and fn_child:id() == pai:id() then
              return ctx.is_cpp -- em C++ método pode ser não-const
            end
          end
          return contexto_mutacao(pai, true)
        end
        -- `ptr->field = ...`: em C não muda `ptr` em si; só `ptr = ...` muda `ptr`.
        return false
      end
    elseif pt == "subscript_expression" then
      local arg = filho_do_campo(pai, "argument")
      if arg and arg:id() == cur:id() then
        local v = arg:type() == "identifier" and visible_vars[obter_texto(arg, fonte)]
        if v and v.stars > 0 and v.array_dims == "" then
          return false
        end
        return contexto_mutacao(pai, true)
      end
    elseif pt == "binary_expression" and ctx.is_cpp then
      -- `std::cin >> x;` ou `oss << x;`
      local op = filho_do_campo(pai, "operator")
      local left = filho_do_campo(pai, "left")
      local right = filho_do_campo(pai, "right")
      local op_txt = op and obter_texto(op, fonte) or ""
      if op_txt == ">>" and right and right:id() == cur:id() then
        return true
      elseif op_txt == "<<" and left and left:id() == cur:id() then
        return true
      end
    end
    return false
  end

  local function visitar(no, em_topo)
    local t = no:type()
    if NOS_IGNORAR_COMENTARIO[t] then
      return
    end

    if t == "this" then
      uses_this = true
      local pai = no:parent()
      if pai and pai:type() == "field_expression" then
        local arg = filho_do_campo(pai, "argument")
        local field = filho_do_campo(pai, "field")
        if arg and arg:id() == no:id() and field then
          local fname = obter_texto(field, fonte)
          local avo = pai:parent()
          if avo and avo:type() == "call_expression" and filho_do_campo(avo, "function"):id() == pai:id() then
            method_calls[fname] = { node = pai, is_this_field = true }
          else
            local mod = contexto_mutacao(pai, false)
            registrar_membro(fname, pai, mod, true)
          end
          return
        end
      end
      uses_this_raw = true
      return
    end

    if t == "declaration" then
      for _, d in ipairs(no:field("declarator")) do
        while d do
          local tam = d:type() == "array_declarator" and filho_do_campo(d, "size")
          if tam then
            visitar(tam, false)
          end
          d = filho_do_campo(d, "declarator")
        end
      end
      local vars = variaveis_de_declaracao(no, fonte, "local")
      -- Inicializadores são avaliados antes de registrar o novo nome no escopo.
      for _, info in ipairs(vars) do
        if info.init_node then
          visitar(info.init_node, false)
        end
      end
      for _, info in ipairs(vars) do
        escopos_sombreados[#escopos_sombreados][info.name] = true
        if em_topo then
          if not declaradas_topo[info.name] then
            ordem_decl_topo[#ordem_decl_topo + 1] = info.name
          end
          declaradas_topo[info.name] = info
        end
      end
      return
    end

    if t == "compound_statement" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      for filho in filhos_nomeados(no) do
        visitar(filho, false)
      end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    end

    if t == "for_statement" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      local init = filho_do_campo(no, "initializer")
      if init then visitar(init, false) end
      local cond = filho_do_campo(no, "condition")
      if cond then visitar(cond, false) end
      local upd = filho_do_campo(no, "update")
      if upd then visitar(upd, false) end
      local body = filho_do_campo(no, "body")
      if body then visitar(body, false) end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    end

    if t == "for_range_loop" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      local right = filho_do_campo(no, "right")
      if right then visitar(right, false) end
      local info = variavel_de_for_range(no, fonte)
      if info then
        escopos_sombreados[#escopos_sombreados][info.name] = true
      end
      local body = filho_do_campo(no, "body")
      if body then visitar(body, false) end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    end

    if t == "lambda_expression" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      local captures = filho_do_campo(no, "captures")
      if captures then
        for filho in filhos_nomeados(captures) do
          visitar(filho, false)
        end
      end
      local decl = filho_do_campo(no, "declarator")
      if decl then
        local params = filho_do_campo(decl, "parameters")
        if params then
          for filho in filhos_nomeados(params) do
            if filho:type() == "parameter_declaration" then
              for _, info in ipairs(variaveis_de_declaracao(filho, fonte, "param")) do
                escopos_sombreados[#escopos_sombreados][info.name] = true
              end
            end
          end
        end
      end
      local body = filho_do_campo(no, "body")
      if body then visitar(body, false) end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    end

    if t == "field_expression" then
      local arg = filho_do_campo(no, "argument")
      if arg then
        visitar(arg, false)
      end
      return
    end

    if t == "qualified_identifier" then
      -- Ex.: `std::cout`, `Foo::bar` — não trata como variável local.
      return
    end

    if t == "sizeof_expression" or t == "cast_expression" then
      local val = filho_do_campo(no, "value")
      if val then
        visitar(val, false)
      end
      return
    end

    if t == "new_expression" then
      local args = filho_do_campo(no, "arguments")
      if args then
        visitar(args, false)
      end
      local placement = filho_do_campo(no, "placement")
      if placement then
        visitar(placement, false)
      end
      local decl = filho_do_campo(no, "declarator")
      if decl then
        visitar(decl, false)
      end
      return
    end

    if t == "type_identifier" or t == "namespace_identifier" or t == "statement_identifier" or t == "field_identifier" then
      return
    end

    if t == "call_expression" then
      local fn_child = filho_do_campo(no, "function")
      local args = filho_do_campo(no, "arguments")
      if fn_child then
        if fn_child:type() == "identifier" then
          local cname = obter_texto(fn_child, fonte)
          if not esta_sombreada(cname) then
            if visible_vars[cname] then
              registrar_input(cname, fn_child, false)
            elseif class_methods[cname] then
              if not class_methods[cname].is_static then
                method_calls[cname] = { node = fn_child, is_this_field = false }
              end
            end
          end
        else
          visitar(fn_child, false)
        end
      end
      if args then
        visitar(args, false)
      end
      return
    end

    if t == "identifier" then
      local nome = obter_texto(no, fonte)
      if esta_sombreada(nome) then
        return
      end
      local mod = contexto_mutacao(no, false)
      if visible_vars[nome] then
        registrar_input(nome, no, mod)
      elseif class_fields[nome] then
        registrar_membro(nome, no, mod, false)
      elseif ctx.class_info and ctx.class_info.class_node == nil then
        -- Classe está em outro arquivo (header): deixa marcado para o clangd confirmar.
        registrar_desconhecido(nome, no, mod)
      end
      return
    end

    for filho in filhos_nomeados(no) do
      visitar(filho, false)
    end
  end

  for _, s in ipairs(sel_info.stmts) do
    visitar(s, sel_info.kind == "statements")
  end

  return {
    declared_top = declaradas_topo,
    declared_top_order = ordem_decl_topo,
    inputs = inputs,
    inputs_order = ordem_inputs,
    member_refs = member_refs,
    member_refs_order = ordem_member_refs,
    unknown_refs = unknown_refs,
    method_calls = method_calls,
    uses_this = uses_this,
    uses_this_raw = uses_this_raw,
  }
end

-- Descobre quais variáveis declaradas no topo da seleção são usadas DEPOIS dela.
local function coletar_variaveis_usadas_depois(ctx, sel_info, declared_top, fonte)
  local usados = {}
  local ordem_usados = {}
  local sel_er, sel_ec = sel_info.replace_range.er, sel_info.replace_range.ec

  local function marcar(nome)
    if declared_top[nome] and not usados[nome] then
      usados[nome] = true
      ordem_usados[#ordem_usados + 1] = nome
    end
  end

  local escopos_sombreados = { {} }
  local function sombreada(nome)
    for i = #escopos_sombreados, 1, -1 do
      if escopos_sombreados[i][nome] then
        return true
      end
    end
    return false
  end

  local function visitar(no)
    local t = no:type()
    if NOS_IGNORAR_COMENTARIO[t] then
      return
    end
    if t == "declaration" then
      local vars = variaveis_de_declaracao(no, fonte, "local")
      for _, info in ipairs(vars) do
        if info.init_node then
          visitar(info.init_node)
        end
      end
      for _, info in ipairs(vars) do
        escopos_sombreados[#escopos_sombreados][info.name] = true
      end
      return
    elseif t == "compound_statement" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      for filho in filhos_nomeados(no) do
        visitar(filho)
      end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    elseif t == "for_statement" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      local init = filho_do_campo(no, "initializer")
      if init then visitar(init) end
      local cond = filho_do_campo(no, "condition")
      if cond then visitar(cond) end
      local upd = filho_do_campo(no, "update")
      if upd then visitar(upd) end
      local body = filho_do_campo(no, "body")
      if body then visitar(body) end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    elseif t == "for_range_loop" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      local right = filho_do_campo(no, "right")
      if right then visitar(right) end
      local info = variavel_de_for_range(no, fonte)
      if info then
        escopos_sombreados[#escopos_sombreados][info.name] = true
      end
      local body = filho_do_campo(no, "body")
      if body then visitar(body) end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    elseif t == "lambda_expression" then
      escopos_sombreados[#escopos_sombreados + 1] = {}
      local captures = filho_do_campo(no, "captures")
      if captures then
        for filho in filhos_nomeados(captures) do
          visitar(filho)
        end
      end
      local decl = filho_do_campo(no, "declarator")
      if decl then
        local params = filho_do_campo(decl, "parameters")
        if params then
          for filho in filhos_nomeados(params) do
            if filho:type() == "parameter_declaration" then
              for _, info in ipairs(variaveis_de_declaracao(filho, fonte, "param")) do
                escopos_sombreados[#escopos_sombreados][info.name] = true
              end
            end
          end
        end
      end
      local body = filho_do_campo(no, "body")
      if body then visitar(body) end
      escopos_sombreados[#escopos_sombreados] = nil
      return
    elseif t == "field_expression" then
      local arg = filho_do_campo(no, "argument")
      if arg then visitar(arg) end
      return
    elseif t == "qualified_identifier" or t == "type_identifier" or t == "field_identifier" then
      return
    elseif t == "sizeof_expression" or t == "cast_expression" then
      local val = filho_do_campo(no, "value")
      if val then visitar(val) end
      return
    elseif t == "identifier" then
      local nome = obter_texto(no, fonte)
      if not sombreada(nome) then
        marcar(nome)
      end
      return
    end
    for filho in filhos_nomeados(no) do
      visitar(filho)
    end
  end

  -- Irmãos posteriores dentro do mesmo bloco e depois nos blocos ancestrais (até fn_body).
  -- Ignora `else_clause` do próprio `if` em que a seleção estiver.
  local filho_atual = sel_info.block
  local stmts_pos_sel = {}
  local ultimo_sel = sel_info.stmts[#sel_info.stmts]

  for irmao in filhos_nomeados(sel_info.block) do
    local ir1, ic1 = irmao:range()
    local _, _, ur2, uc2 = ultimo_sel:range()
    if antes_ou_igual(ur2, uc2, ir1, ic1) then
      stmts_pos_sel[#stmts_pos_sel + 1] = irmao
    end
  end

  for _, st in ipairs(stmts_pos_sel) do
    visitar(st)
  end

  local pai = filho_atual:parent()
  while pai and no_contem_no(ctx.fn_body, filho_atual) and filho_atual:id() ~= ctx.fn_body:id() do
    local pt = pai:type()
    if pt == "compound_statement" then
      local _, _, fr2, fc2 = filho_atual:range()
      for irmao in filhos_nomeados(pai) do
        local ir1, ic1 = irmao:range()
        if antes_ou_igual(fr2, fc2, ir1, ic1) and irmao:id() ~= filho_atual:id() then
          visitar(irmao)
        end
      end
    elseif pt == "for_statement" then
      local upd = filho_do_campo(pai, "update")
      local cond = filho_do_campo(pai, "condition")
      if upd then visitar(upd) end
      if cond then visitar(cond) end
    elseif pt == "while_statement" or pt == "do_statement" then
      local cond = filho_do_campo(pai, "condition")
      if cond then visitar(cond) end
    end
    filho_atual = pai
    pai = filho_atual:parent()
  end

  -- Mantém a ordem original de declaração.
  local saidas = {}
  for _, nome in ipairs(ordem_usados) do
    if antes_ou_igual(0, 0, sel_er, sel_ec) then
      saidas[#saidas + 1] = declared_top[nome]
    end
  end
  return saidas
end

-- ---------------------------------------------------------------------------
-- Construção de texto (assinatura, corpo, chamada e pontos de inserção)
-- ---------------------------------------------------------------------------

local function aplicar_substituicoes_no_trecho(texto_base, base_row, base_col, linhas_fonte, subs)
  if #subs == 0 then
    return texto_base
  end
  local base_off = pos_para_offset(linhas_fonte, base_row, base_col)
  local convertidas = {}
  for _, s in ipairs(subs) do
    local sr, sc, er, ec = s.node:range()
    local s_off = pos_para_offset(linhas_fonte, sr, sc) - base_off
    local e_off = pos_para_offset(linhas_fonte, er, ec) - base_off
    if s_off >= 0 and e_off <= #texto_base then
      convertidas[#convertidas + 1] = { s_off = s_off, e_off = e_off, text = s.text }
    end
  end
  table.sort(convertidas, function(a, b)
    if a.s_off ~= b.s_off then
      return a.s_off > b.s_off
    end
    return a.e_off > b.e_off
  end)

  local out = texto_base
  for _, s in ipairs(convertidas) do
    out = out:sub(1, s.s_off) .. s.text .. out:sub(s.e_off + 1)
  end
  return out
end

local function escolher_nome_unico(desejado, usados)
  if not usados[desejado] then
    return desejado
  end
  local i = 1
  while usados[desejado .. "_" .. i] do
    i = i + 1
  end
  return desejado .. "_" .. i
end

-- Decide a assinatura de um parâmetro (C++ por valor/ref/const-ref; C por valor/ponteiro).
local function montar_parametro(info, modified, is_cpp, nome_param, forcar_const)
  local tipo_completo = info.resolved_type or info.type_str or "auto"
  local e_array = info.array_dims and info.array_dims ~= ""
  local ja_ref = tipo_completo:find("&", 1, true) ~= nil
  local eh_const = forcar_const or eh_tipo_const(info)

  -- Array fixo decai para ponteiro ao passar como parâmetro.
  if e_array then
    local decl = formatar_declaracao(
      info.base_type .. string.rep("*", info.stars or 0), nome_param, info.array_dims)
    return decl, nome_param, false
  end

  if is_cpp then
    -- Já é referência (ex.: `int& r` ou `const T& r`): preserva.
    if ja_ref then
      return formatar_declaracao(tipo_completo, nome_param), nome_param, false
    end
    if modified and not eh_const then
      return formatar_declaracao(tipo_completo .. "&", nome_param), nome_param, false
    end
    if eh_tipo_escalar(tipo_completo) then
      local sem_const = remover_const_valor(tipo_completo)
      return formatar_declaracao(sem_const, nome_param), nome_param, false
    end
    local base_ref = eh_const and tipo_completo or ("const " .. tipo_completo)
    if base_ref:match("^const%s+const%s+") then
      base_ref = base_ref:gsub("^const%s+const%s+", "const ")
    end
    return formatar_declaracao(base_ref .. "&", nome_param), nome_param, false
  end

  -- C puro: sem referências; se o parâmetro é modificado, passa por ponteiro.
  if modified and not eh_const then
    return formatar_declaracao(tipo_completo .. "*", nome_param), "&" .. nome_param, true
  end
  return formatar_declaracao(remover_const_valor(tipo_completo), nome_param), nome_param, false
end

local function calcular_edicoes_texto(ctx, sel_info, analise, fluxo, saidas, nome, modo, linhas, indent_unit)
  -- `modo`: "method" ou "function"
  local avisos = {}

  if #saidas > 1 then
    local nomes = {}
    for _, o in ipairs(saidas) do
      nomes[#nomes + 1] = o.name
    end
    return nil, string.format(
      "Mais de uma variável declarada na seleção é usada depois (%s); refatore manualmente primeiro",
      table.concat(nomes, ", ")
    )
  end

  if #saidas == 1 and fluxo.has_return then
    return nil, "A seleção contém 'return' e também declara uma variável usada depois"
  end

  local params_decl = {}
  local args_call = {}
  local subs = {}
  local nomes_usados = {}
  local nomes_params = {}

  for _, nome_d in ipairs(analise.declared_top_order) do
    nomes_usados[nome_d] = true
  end
  for _, nome_in in ipairs(analise.inputs_order) do
    nomes_usados[nome_in] = true
  end

  local class_info = ctx.class_info
  local precisa_self = false
  local self_nome = nil
  local self_const = false
  local membros_privados = {}

  if modo == "function" and class_info then
    local tem_chamada_metodo = next(analise.method_calls) ~= nil
    if analise.uses_this_raw or tem_chamada_metodo then
      precisa_self = true
      self_const = class_info.is_const
      self_nome = escolher_nome_unico("self", nomes_usados)
      nomes_usados[self_nome] = true
      local tipo_self = (self_const and "const " or "") .. class_info.scope_text .. "&"
      params_decl[#params_decl + 1] = tipo_self .. " " .. self_nome
      args_call[#args_call + 1] = "*this"

      for mname, mref in pairs(analise.member_refs) do
        if mref.info and mref.info.access ~= "public" then
          membros_privados[mname] = true
        end
        for _, r in ipairs(mref.refs) do
          subs[#subs + 1] = { node = r.node, text = self_nome .. "." .. mname }
        end
      end
      for mname, mcall in pairs(analise.method_calls) do
        if class_info.methods[mname] and class_info.methods[mname].access ~= "public" then
          membros_privados[mname] = true
        end
        subs[#subs + 1] = { node = mcall.node, text = self_nome .. "." .. mname }
      end
      if analise.uses_this_raw then
        -- Reescreve `this` isolado para `(&self)`.
        local function buscar_this_puro(no)
          if no:type() == "this" then
            local p = no:parent()
            if not (p and p:type() == "field_expression" and filho_do_campo(p, "argument"):id() == no:id()) then
              subs[#subs + 1] = { node = no, text = "(&" .. self_nome .. ")" }
            end
            return
          end
          for f in filhos_nomeados(no) do
            buscar_this_puro(f)
          end
        end
        for _, s in ipairs(sel_info.stmts) do
          buscar_this_puro(s)
        end
      end
    end
  end

  -- Parâmetros vindos de variáveis locais / parâmetros da função envolvente.
  for _, vname in ipairs(analise.inputs_order) do
    local entry = analise.inputs[vname]
    local pdecl, arg, eh_ptr_c = montar_parametro(entry.info, entry.modified, ctx.is_cpp, vname, false)
    params_decl[#params_decl + 1] = pdecl
    args_call[#args_call + 1] = arg
    nomes_params[vname] = true
    local fonte_atual = table.concat(linhas, "\n")
    if eh_ptr_c then
      for _, rnode in ipairs(entry.refs) do
        local p = rnode:parent()
        if p and p:type() == "pointer_expression" and obter_texto(filho_do_campo(p, "operator"), fonte_atual) == "&" then
          subs[#subs + 1] = { node = p, text = vname }
        else
          subs[#subs + 1] = { node = rnode, text = "(*" .. vname .. ")" }
        end
      end
    end
  end

  -- Quando extrai para FUNÇÃO fora da classe sem `self`, passa os membros usados por parâmetro
  -- (funciona mesmo para membros privados porque a chamada acontece dentro do método!).
  if modo == "function" and class_info and not precisa_self then
    for _, mname in ipairs(analise.member_refs_order) do
      local mentry = analise.member_refs[mname]
      if mentry.info then
        local pname = mname
        if nomes_params[pname] or analise.declared_top[pname] then
          pname = escolher_nome_unico("m_" .. mname, nomes_usados)
          nomes_usados[pname] = true
        end
        local pdecl, arg = montar_parametro(mentry.info, mentry.modified, true, pname, class_info.is_const)
        params_decl[#params_decl + 1] = pdecl
        args_call[#args_call + 1] = mname
        for _, r in ipairs(mentry.refs) do
          if r.is_this_field or pname ~= mname then
            subs[#subs + 1] = { node = r.node, text = pname }
          end
        end
      end
    end
  end

  -- Variável de saída única (ou array fixo passado como parâmetro de saída).
  local out_info = saidas[1]
  local out_array = out_info and out_info.array_dims and out_info.array_dims ~= ""
  local ret_type = "void"
  local decl_array
  if out_array then
    decl_array = obter_texto(out_info.decl_node, table.concat(linhas, "\n"))
    subs[#subs + 1] = { node = out_info.decl_node, text = "" }
    params_decl[#params_decl + 1] = formatar_declaracao(
      out_info.base_type .. string.rep("*", out_info.stars), out_info.name, out_info.array_dims)
    args_call[#args_call + 1] = out_info.name
  elseif sel_info.kind == "expression" then
    ret_type = remover_const_valor(sel_info.expr_type or (ctx.is_cpp and "auto" or "int"))
  elseif fluxo.has_return then
    ret_type = ctx.return_type
  elseif out_info then
    ret_type = remover_const_valor(out_info.resolved_type or out_info.type_str)
  end

  local params_str = table.concat(params_decl, ", ")
  if not ctx.is_cpp and params_str == "" then
    params_str = "void"
  end
  local args_str = table.concat(args_call, ", ")

  -- Monta o corpo com substituições aplicadas em ordem reversa de offset.
  local rr = sel_info.replace_range
  local corpo_sub = aplicar_substituicoes_no_trecho(sel_info.body_text_raw, rr.sr, rr.sc, linhas, subs)
  local corpo_dedent = dedentar_bloco(corpo_sub, sel_info.first_stmt_indent)
  if sel_info.kind == "expression" then
    corpo_dedent = "return " .. trim(corpo_dedent) .. ";"
  elseif out_info and not out_array then
    corpo_dedent = corpo_dedent .. "\nreturn " .. out_info.name .. ";"
  end

  -- Texto que substitui a seleção no ponto de chamada.
  local chamada
  if sel_info.kind == "expression" then
    chamada = string.format("%s(%s)", nome, args_str)
  elseif out_array then
    chamada = string.format("%s\n%s%s(%s);", decl_array, sel_info.call_indent, nome, args_str)
  elseif out_info then
    local decl_tipo = out_info.resolved_type or out_info.type_str
    chamada = string.format("%s = %s(%s);", formatar_declaracao(decl_tipo, out_info.name), nome, args_str)
  elseif fluxo.has_return then
    chamada = string.format("return %s(%s);", nome, args_str)
  else
    chamada = string.format("%s(%s);", nome, args_str)
  end

  if sel_info.inner_block then
    chamada = "{\n" .. sel_info.call_indent .. indent_unit .. chamada .. "\n" .. sel_info.call_indent .. "}"
  end

  -- Avisos úteis sobre acesso privado / tipos auto não resolvidos.
  if next(membros_privados) ~= nil then
    local lista = vim.tbl_keys(membros_privados)
    table.sort(lista)
    avisos[#avisos + 1] = string.format(
      "A função externa acessa membro(s) privado(s)/protegido(s) (%s): adicione `friend` na classe ou use 'Extrair para método'.",
      table.concat(lista, ", ")
    )
  end

  if sel_info.kind == "expression" and not sel_info.expr_type then
    if not ctx.is_cpp then
      avisos[#avisos + 1] = "Retorno assumido como int; confira o tipo."
    elseif class_info and class_info.inline_method and (modo == "method" or precisa_self) then
      avisos[#avisos + 1] = "Retorno 'auto' dentro de classe pode não compilar; troque pelo tipo real."
    end
  end

  if not ctx.is_cpp and ret_type == "auto" then
    avisos[#avisos + 1] = "Não foi possível deduzir o tipo de retorno em C; revise a assinatura gerada."
  end

  return {
    ret_type = ret_type,
    params_str = params_str,
    corpo_dedent = corpo_dedent,
    chamada = chamada,
    precisa_self = precisa_self,
    avisos = avisos,
    nome = nome,
  }
end

-- Calcula a lista de edições { sr, sc, er, ec, text } para um único buffer.
local function montar_edicoes(ctx, sel_info, gerado, linhas, indent_unit, modo, buf_path)
  local edicoes = {}
  local class_info = ctx.class_info

  -- Edição 1: substituir a seleção pela chamada.
  edicoes[#edicoes + 1] = {
    sr = sel_info.replace_range.sr,
    sc = sel_info.replace_range.sc,
    er = sel_info.replace_range.er,
    ec = sel_info.replace_range.ec,
    text = gerado.chamada,
  }

  local header_edit = nil

  if modo == "method" and class_info then
    local quals_sufixo = ""
    if class_info.is_const then quals_sufixo = quals_sufixo .. " const" end
    if class_info.is_volatile then quals_sufixo = quals_sufixo .. " volatile" end
    local static_prefix = class_info.is_static and "static " or ""

    if class_info.inline_method then
      -- Insere no final da classe (antes de `};`) sob `private:` para NUNCA alterar
      -- a visibilidade dos membros existentes abaixo do método atual!
      local body = filho_do_campo(class_info.class_node, "body")
      local _, _, br2, bc2 = body:range()
      local close_row = br2
      local close_col = math.max(0, bc2 - 1)
      local class_indent = indentacao_da_linha(linhas, (class_info.class_node:range()))
      local member_indent = class_indent .. indent_unit
      local corpo_ind = reindentar_bloco(gerado.corpo_dedent, member_indent .. indent_unit)
      local acesso_atual = ultimo_acesso_em_classe(class_info.class_node, table.concat(linhas, "\n"))
      local label = (acesso_atual == "private") and "" or (class_indent .. "private:\n")
      local metodo_txt = string.format(
        "\n%s%s%s%s %s(%s)%s {\n%s\n%s}\n%s",
        label,
        member_indent,
        static_prefix,
        gerado.ret_type,
        gerado.nome,
        gerado.params_str,
        quals_sufixo,
        corpo_ind,
        member_indent,
        class_indent
      )
      edicoes[#edicoes + 1] = {
        sr = close_row,
        sc = close_col,
        er = close_row,
        ec = close_col,
        text = metodo_txt,
      }
    else
      -- Método out-of-line: definição antes do método atual + declaração na classe.
      local anchor_row = (ctx.fn_anchor:range())
      local def_indent = indentacao_da_linha(linhas, anchor_row)
      local corpo_ind = reindentar_bloco(gerado.corpo_dedent, def_indent .. indent_unit)
      local tmpl = ctx.fn_template_header and (def_indent .. ctx.fn_template_header .. "\n") or ""
      local def_txt = string.format(
        "%s%s%s %s::%s(%s)%s {\n%s\n%s}\n\n",
        tmpl,
        def_indent,
        gerado.ret_type,
        class_info.scope_text,
        gerado.nome,
        gerado.params_str,
        quals_sufixo,
        corpo_ind,
        def_indent
      )
      edicoes[#edicoes + 1] = {
        sr = anchor_row,
        sc = 0,
        er = anchor_row,
        ec = 0,
        text = def_txt,
      }

      if class_info.class_node then
        -- Classe está no mesmo arquivo!
        local cbuf_lines = class_info.class_lines or linhas
        local cfonte = table.concat(cbuf_lines, "\n")
        local body = filho_do_campo(class_info.class_node, "body")
        local _, _, br2, bc2 = body:range()
        local close_row = br2
        local close_col = math.max(0, bc2 - 1)
        local class_indent = indentacao_da_linha(cbuf_lines, (class_info.class_node:range()))
        local member_indent = class_indent .. indent_unit
        local acesso_atual = ultimo_acesso_em_classe(class_info.class_node, cfonte)
        local label = (acesso_atual == "private") and "" or (class_indent .. "private:\n")
        local decl_txt = string.format(
          "\n%s%s%s%s %s(%s)%s;\n%s",
          label,
          member_indent,
          static_prefix,
          gerado.ret_type,
          gerado.nome,
          gerado.params_str,
          quals_sufixo,
          class_indent
        )
        if class_info.class_bufnr then
          header_edit = {
            bufnr = class_info.class_bufnr,
            sr = close_row,
            sc = close_col,
            er = close_row,
            ec = close_col,
            text = decl_txt,
          }
        else
          edicoes[#edicoes + 1] = {
            sr = close_row,
            sc = close_col,
            er = close_row,
            ec = close_col,
            text = decl_txt,
          }
        end
      end
    end
  else
    -- Extração para FUNÇÃO livre.
    local linkage = ""
    if e_header(buf_path or "") then
      linkage = "inline "
    else
      linkage = "static "
    end

    if class_info and class_info.inline_method and gerado.precisa_self then
      -- Forward declaration antes da classe, definição logo após `class Foo { ... };`.
      local outer = class_info.outer_anchor
      local start_row = (outer:range())
      local outer_indent = indentacao_da_linha(linhas, start_row)
      local _, _, end_row, end_col = outer:range()
      -- Pula `;` final da definição da classe se houver.
      local linha_fim = linhas[end_row + 1] or ""
      if linha_fim:sub(end_col + 1, end_col + 1) == ";" then
        end_col = end_col + 1
      end
      local fwd_cls = string.format("%s%s %s;\n", outer_indent, class_info.class_kind, class_info.class_name)
      local fwd_fn = string.format(
        "%s%s%s %s(%s);\n\n",
        outer_indent,
        linkage,
        gerado.ret_type,
        gerado.nome,
        gerado.params_str
      )
      local corpo_ind = reindentar_bloco(gerado.corpo_dedent, outer_indent .. indent_unit)
      local def_fn = string.format(
        "\n\n%s%s%s %s(%s) {\n%s\n%s}",
        outer_indent,
        linkage,
        gerado.ret_type,
        gerado.nome,
        gerado.params_str,
        corpo_ind,
        outer_indent
      )
      edicoes[#edicoes + 1] = { sr = start_row, sc = 0, er = start_row, ec = 0, text = fwd_cls .. fwd_fn }
      edicoes[#edicoes + 1] = { sr = end_row, sc = end_col, er = end_row, ec = end_col, text = def_fn }
    else
      local anchor = (class_info and class_info.inline_method) and class_info.outer_anchor or ctx.fn_anchor
      local anchor_row = (anchor:range())
      local fn_indent = indentacao_da_linha(linhas, anchor_row)
      local corpo_ind = reindentar_bloco(gerado.corpo_dedent, fn_indent .. indent_unit)
      local tmpl = (ctx.fn_template_header and not (class_info and class_info.inline_method))
          and (fn_indent .. ctx.fn_template_header .. "\n")
        or ""
      -- Em função livre dentro de `namespace`, `static` funciona bem em `.cpp`/`.c`.
      local def_txt = string.format(
        "%s%s%s%s %s(%s) {\n%s\n%s}\n\n",
        tmpl,
        fn_indent,
        linkage,
        gerado.ret_type,
        gerado.nome,
        gerado.params_str,
        corpo_ind,
        fn_indent
      )
      edicoes[#edicoes + 1] = { sr = anchor_row, sc = 0, er = anchor_row, ec = 0, text = def_txt }
    end
  end

  -- Ordena de baixo para cima / direita para esquerda para nenhum edit deslocar os outros.
  table.sort(edicoes, function(a, b)
    if a.sr ~= b.sr then return a.sr > b.sr end
    if a.sc ~= b.sc then return a.sc > b.sc end
    if a.er ~= b.er then return a.er > b.er end
    return a.ec > b.ec
  end)

  return edicoes, header_edit
end

local function aplicar_edicoes_buffer(bufnr, edicoes)
  for _, e in ipairs(edicoes) do
    local linhas_texto = vim.split(e.text, "\n", { plain = true })
    vim.api.nvim_buf_set_text(bufnr, e.sr, e.sc, e.er, e.ec, linhas_texto)
  end
end

-- ---------------------------------------------------------------------------
-- Integração com clangd (hover para tipos `auto` e definition para classes externas)
-- ---------------------------------------------------------------------------

local function obter_clangd(bufnr)
  return vim.lsp.get_clients({ bufnr = bufnr, name = "clangd" })[1]
end

local function extrair_tipo_de_hover(hover_result, var_name)
  if not hover_result or not hover_result.contents then
    return nil
  end
  local texto = ""
  local c = hover_result.contents
  if type(c) == "string" then
    texto = c
  elseif type(c) == "table" then
    if c.value then
      texto = c.value
    else
      local partes = {}
      for _, item in ipairs(c) do
        partes[#partes + 1] = type(item) == "string" and item or (item.value or "")
      end
      texto = table.concat(partes, "\n")
    end
  end

  -- Procura `Type: ...` ou bloco ```cpp\n<decl>\n``` no hover do clangd.
  local explicit = texto:match("Type:%s*`([^`]+)`")
  if explicit then
    return normalizar_espacos(explicit)
  end

  local bloco = texto:match("```[cC][pP]*\n(.-)\n```") or texto:match("```\n(.-)\n```")
  if not bloco then
    return nil
  end

  -- Linhas típicas do clangd 23:
  --   `int x = 1`
  --   `// In Foo`
  --   `std::vector<int> v`
  for linha in vim.gsplit(bloco, "\n", { plain = true }) do
    local l = trim(linha)
    if l ~= "" and not l:match("^//") and not l:match("^#") then
      -- Caso com nome da variável: `<tipo> <var_name> [= ...]` ou `[...];`
      if var_name then
        local antes_eq = trim((l:gsub("%s*=.*$", "")):gsub(";%s*$", ""))
        -- Remove `const` duplicado em `aka` depois.
        local padrao = "^(.-)%s*" .. vim.pesc(var_name) .. "$"
        local t = antes_eq:match(padrao)
        if t and trim(t) ~= "" and not tem_auto(t) then
          return normalizar_espacos(t)
        end
        -- Formato `aka` do clangd (quando enabled): `auto x = ... // (aka: int)`
      else
        -- Hover em expressão: clangd costuma devolver `Type: ...` ou só o tipo.
        local sem_cmt = trim((l:gsub("%s*//.*$", "")):gsub(";%s*$", ""))
        if sem_cmt ~= "" and not tem_auto(sem_cmt) then
          return sem_cmt
        end
      end
    end
  end

  -- Fallback: procura `(aka ...)` no hover.
  local aka = texto:match("%(aka%s+([^%)]+)%)")
  if aka and not tem_auto(aka) then
    return normalizar_espacos(aka)
  end
  return nil
end

local function requisitar_hover_tipo(client, bufnr, node, var_name, cb)
  if not client or not node then
    return cb(nil)
  end
  local r, c = node:range()
  local params = {
    textDocument = vim.lsp.util.make_text_document_params(bufnr),
    position = { line = r, character = c },
  }
  client:request("textDocument/hover", params, function(err, res)
    if err then
      return cb(nil)
    end
    cb(extrair_tipo_de_hover(res, var_name))
  end, bufnr)
end

local function resolver_classe_externa_via_clangd(client, bufnr, class_info, cb)
  if not client or not class_info or not class_info.needs_resolve or not class_info.scope_ident_node then
    return cb(class_info)
  end
  local r, c = class_info.scope_ident_node:range()
  local params = {
    textDocument = vim.lsp.util.make_text_document_params(bufnr),
    position = { line = r, character = c },
  }
  client:request("textDocument/definition", params, function(err, res)
    if err or not res then
      return cb(nil)
    end
    local locs = vim.islist(res) and res or { res }
    local loc = locs[1]
    if not loc then
      return cb(nil)
    end
    local uri = loc.targetUri or loc.uri
    local range = loc.targetSelectionRange or loc.range
    if not uri or not range then
      return cb(nil)
    end
    local target_buf = vim.uri_to_bufnr(uri)
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(target_buf) then
        return cb(nil)
      end
      vim.fn.bufload(target_buf)
      local target_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
      local target_fonte = table.concat(target_lines, "\n")
      local lang = (vim.bo[target_buf].filetype == "c") and "c" or "cpp"
      local ok_p, parser = pcall(vim.treesitter.get_string_parser, target_fonte, lang)
      if not ok_p then
        return cb(nil)
      end
      local tree = parser:parse()[1]
      local root = tree:root()
      local no = root:named_descendant_for_range(
        range.start.line,
        range.start.character,
        range.start.line,
        range.start.character + 1
      )
      local anc = no
      while anc do
        local t = anc:type()
        if t == "namespace_definition" then
          -- É um namespace (`ns::func`), NÃO uma classe!
          return cb(nil)
        elseif (t == "class_specifier" or t == "struct_specifier") and filho_do_campo(anc, "body") then
          local campos, metodos = coletar_membros_classe(anc, target_fonte)
          class_info.class_node = anc
          class_info.class_bufnr = target_buf
          class_info.class_lines = target_lines
          class_info.class_kind = (t == "struct_specifier") and "struct" or "class"
          class_info.fields = campos
          class_info.methods = metodos
          class_info._parser = parser
          class_info._tree = tree
          class_info.needs_resolve = false
          return cb(class_info)
        end
        anc = anc:parent()
      end
      cb(nil)
    end)
  end, bufnr)
end

-- Resolve tipos `auto`, tipo da expressão extraída e membros desconhecidos via clangd.
local function enriquecer_tipos_async(bufnr, ctx, sel_info, analise, saidas, cb)
  local client = obter_clangd(bufnr)
  local tarefas = {}

  if client then
    -- Variáveis de entrada com `auto`.
    for _, vname in ipairs(analise.inputs_order) do
      local info = analise.inputs[vname].info
      if tem_auto(info.type_str) then
        tarefas[#tarefas + 1] = function(done)
          requisitar_hover_tipo(client, bufnr, info.ident_node, info.name, function(tipo)
            if tipo then
              info.resolved_type = tipo
            end
            done()
          end)
        end
      end
    end

    -- Saída com `auto`.
    if saidas[1] and tem_auto(saidas[1].type_str) then
      local out = saidas[1]
      tarefas[#tarefas + 1] = function(done)
        requisitar_hover_tipo(client, bufnr, out.ident_node, out.name, function(tipo)
          if tipo then
            out.resolved_type = tipo
          end
          done()
        end)
      end
    end

  end

  if #tarefas == 0 then
    return cb()
  end

  local restantes = #tarefas
  local finalizado = false
  local function concluir()
    if not finalizado then
      finalizado = true
      cb()
    end
  end
  for _, fn in ipairs(tarefas) do
    fn(function()
      restantes = restantes - 1
      if restantes == 0 then
        concluir()
      end
    end)
  end
  -- Safeguard para nunca travar se o clangd não responder.
  vim.defer_fn(concluir, 1500)
end

-- ---------------------------------------------------------------------------
-- API interna (exposta para testes automatizados sem precisar de UI)
-- ---------------------------------------------------------------------------

local function analisar_fonte(fonte, is_cpp, sel, linhas)
  local lang = is_cpp and "cpp" or "c"
  local ok_p, parser = pcall(vim.treesitter.get_string_parser, fonte, lang)
  if not ok_p then
    return nil, "Parser tree-sitter '" .. lang .. "' não está instalado"
  end
  local tree = parser:parse()[1]
  local root = tree:root()
  linhas = linhas or linhas_de_fonte(fonte)

  local trimmed = trim_range(linhas, sel.sr, sel.sc, sel.er, sel.ec)
  if not trimmed then
    return nil, "Seleção vazia"
  end

  local ctx = encontrar_contexto(root, fonte, trimmed, is_cpp)
  if not ctx then
    return nil, "A seleção precisa estar dentro de uma função ou método"
  end

  local sel_info, err_sel = classificar_selecao(ctx, trimmed, linhas)
  if not sel_info then
    return nil, err_sel
  end

  local fluxo, err_fluxo = validar_fluxo_controle(sel_info)
  if not fluxo then
    return nil, err_fluxo
  end

  local visible_vars = coletar_variaveis_visiveis(ctx, sel_info, fonte)
  local analise = analisar_selecao(ctx, sel_info, visible_vars, fonte)
  local saidas = coletar_variaveis_usadas_depois(ctx, sel_info, analise.declared_top, fonte)

  return {
    ctx = ctx,
    sel_info = sel_info,
    fluxo = fluxo,
    analise = analise,
    saidas = saidas,
    linhas = linhas,
    fonte = fonte,
  }
end

local function executar_em_texto(fonte, is_cpp, sel, nome, modo, opts)
  opts = opts or {}
  local dados, err = analisar_fonte(fonte, is_cpp, sel)
  if not dados then
    return nil, err
  end
  if modo == "method" and not dados.ctx.class_info then
    return nil, "A seleção não está dentro de uma classe/struct C++"
  end

  if opts.tipos_resolvidos then
    for vname, tipo in pairs(opts.tipos_resolvidos) do
      if dados.analise.inputs[vname] then
        dados.analise.inputs[vname].info.resolved_type = tipo
      end
      if dados.saidas[1] and dados.saidas[1].name == vname then
        dados.saidas[1].resolved_type = tipo
      end
    end
  end
  if opts.expr_type then
    dados.sel_info.expr_type = opts.expr_type
  end

  local indent_unit = opts.indent_unit or "    "
  local gerado, err_gen = calcular_edicoes_texto(
    dados.ctx,
    dados.sel_info,
    dados.analise,
    dados.fluxo,
    dados.saidas,
    nome,
    modo,
    dados.linhas,
    indent_unit
  )
  if not gerado then
    return nil, err_gen
  end

  local edicoes, header_edit = montar_edicoes(
    dados.ctx,
    dados.sel_info,
    gerado,
    dados.linhas,
    indent_unit,
    modo,
    opts.buf_path or (is_cpp and "teste.cpp" or "teste.c")
  )

  -- Aplica as edições em string (para testes sem buffer).
  local out = fonte
  for _, e in ipairs(edicoes) do
    local l = linhas_de_fonte(out)
    local s_off = pos_para_offset(l, e.sr, e.sc)
    local e_off = pos_para_offset(l, e.er, e.ec)
    out = out:sub(1, s_off) .. e.text .. out:sub(e_off + 1)
  end

  return out, nil, gerado.avisos, header_edit
end

-- ---------------------------------------------------------------------------
-- Fluxo interativo integrado ao <leader>la visual
-- ---------------------------------------------------------------------------

local function aplicar_acao_lsp(item)
  local client = item.client
  local action = item.action
  local function executar(res)
    if res.edit then
      vim.lsp.util.apply_workspace_edit(res.edit, client.offset_encoding)
    end
    if res.command then
      client:exec_cmd(res.command)
    end
  end
  if not action.edit and client:supports_method("codeAction/resolve") and action.data then
    client:request("codeAction/resolve", action, function(err, resolved)
      if err then
        vim.notify(err.message or tostring(err), vim.log.levels.ERROR)
        return
      end
      executar(resolved or action)
    end)
  else
    executar(action)
  end
end

local function executar_extracao_interativa(bufnr, dados, modo)
  local padrao = (modo == "method") and "novo_metodo" or "nova_funcao"
  local prompt = (modo == "method") and "Nome do novo método: " or "Nome da nova função: "

  vim.ui.input({ prompt = prompt, default = padrao }, function(nome)
    if not nome or nome == "" then
      return
    end
    if not nome:match(IDENT_VALIDO) then
      vim.notify("Nome inválido para C/C++: '" .. nome .. "'", vim.log.levels.ERROR)
      return
    end

    enriquecer_tipos_async(bufnr, dados.ctx, dados.sel_info, dados.analise, dados.saidas, function()
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(bufnr) then
          return
        end
        local indent_unit = unidade_indentacao(bufnr)
        local gerado, err_gen = calcular_edicoes_texto(
          dados.ctx,
          dados.sel_info,
          dados.analise,
          dados.fluxo,
          dados.saidas,
          nome,
          modo,
          dados.linhas,
          indent_unit
        )
        if not gerado then
          vim.notify("Extração cancelada: " .. err_gen, vim.log.levels.WARN)
          return
        end

        local buf_path = vim.api.nvim_buf_get_name(bufnr)
        local edicoes, header_edit = montar_edicoes(
          dados.ctx,
          dados.sel_info,
          gerado,
          dados.linhas,
          indent_unit,
          modo,
          buf_path
        )

        aplicar_edicoes_buffer(bufnr, edicoes)

        if header_edit and vim.api.nvim_buf_is_valid(header_edit.bufnr) then
          aplicar_edicoes_buffer(header_edit.bufnr, { header_edit })
          local hname = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(header_edit.bufnr), ":t")
          vim.notify("Declaração adicionada em " .. hname .. " (salve o header para compilar)", vim.log.levels.INFO)
        end

        for _, aviso in ipairs(gerado.avisos) do
          vim.notify(aviso, vim.log.levels.WARN)
        end
      end)
    end)
  end)
end

function M.code_action()
  local bufnr = vim.api.nvim_get_current_buf()
  local sel, mode = capturar_selecao_visual(bufnr)

  -- Sai do modo visual antes de abrir os menus assíncronos.
  local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
  vim.api.nvim_feedkeys(esc, "nx", false)

  if not sel or (mode ~= "v" and mode ~= "V") then
    return vim.lsp.buf.code_action()
  end

  local linhas = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local fonte = table.concat(linhas, "\n")
  local is_cpp = (vim.bo[bufnr].filetype == "cpp")

  local dados, erro = analisar_fonte(fonte, is_cpp, sel, linhas)
  if not dados then
    vim.notify("Extração indisponível: " .. tostring(erro), vim.log.levels.WARN)
  end

  local function abrir_menu(dados_finais)
    -- Requisita também as ações normais do clangd (ex.: Extract variable, quick fixes).
    local clientes = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/codeAction" })
    local opcoes = {}

    if dados_finais then
      if dados_finais.ctx.class_info then
        opcoes[#opcoes + 1] = {
          kind = "custom",
          modo = "method",
          label = "[C/C++] Extrair para método",
          dados = dados_finais,
        }
      end
      opcoes[#opcoes + 1] = {
        kind = "custom",
        modo = "function",
        label = "[C/C++] Extrair para função",
        dados = dados_finais,
      }
    end

    local function mostrar()
      if #opcoes == 0 then
        vim.notify("Nenhuma ação de código disponível para essa seleção", vim.log.levels.INFO)
        return
      end
      vim.ui.select(opcoes, {
        prompt = "Ações de código:",
        format_item = function(item)
          return item.label
        end,
      }, function(escolha)
        if not escolha then
          return
        end
        if escolha.kind == "custom" then
          executar_extracao_interativa(bufnr, escolha.dados, escolha.modo)
        else
          aplicar_acao_lsp(escolha)
        end
      end)
    end

    if #clientes == 0 then
      return mostrar()
    end

    local restantes = #clientes
    for _, client in ipairs(clientes) do
      local range_params = vim.lsp.util.make_given_range_params(
        { sel.sr + 1, sel.sc },
        { sel.er + 1, sel.ec },
        bufnr,
        client.offset_encoding
      )
      local diags = vim.diagnostic.get(bufnr)
      local ctx_diags = {}
      for _, d in ipairs(diags) do
        if d.lnum >= sel.sr and d.lnum <= sel.er and d.user_data and d.user_data.lsp then
          ctx_diags[#ctx_diags + 1] = d.user_data.lsp
        end
      end
      range_params.context = {
        diagnostics = ctx_diags,
        triggerKind = vim.lsp.protocol.CodeActionTriggerKind.Invoked,
      }
      client:request("textDocument/codeAction", range_params, function(err, res)
        if not err and res then
          for _, act in ipairs(res) do
            opcoes[#opcoes + 1] = {
              kind = "lsp",
              client = client,
              action = act,
              label = act.title .. " (" .. client.name .. ")",
            }
          end
        end
        restantes = restantes - 1
        if restantes == 0 then
          mostrar()
        end
      end, bufnr)
    end
  end

  if dados and dados.ctx.class_info and dados.ctx.class_info.needs_resolve then
    resolver_classe_externa_via_clangd(obter_clangd(bufnr), bufnr, dados.ctx.class_info, function(resolved)
      -- Se o clangd descobrir que `Foo::bar` é na verdade um namespace, zera `class_info`
      -- (assim o menu só mostra "Extrair para função"!).
      dados.ctx.class_info = resolved
      -- Reanalisa a seleção com os membros/métodos carregados do header!
      if resolved then
        local name_node = dados.ctx.func_decl and filho_do_campo(dados.ctx.func_decl, "declarator")
        if name_node and name_node:type() == "qualified_identifier" then
          local method_bare = obter_texto(filho_do_campo(name_node, "name"), dados.fonte)
          if resolved.methods[method_bare] and resolved.methods[method_bare].is_static then
            resolved.is_static = true
          end
        end
      end
      local visible_vars = coletar_variaveis_visiveis(dados.ctx, dados.sel_info, dados.fonte)
      dados.analise = analisar_selecao(dados.ctx, dados.sel_info, visible_vars, dados.fonte)
      dados.saidas = coletar_variaveis_usadas_depois(dados.ctx, dados.sel_info, dados.analise.declared_top, dados.fonte)
      abrir_menu(dados)
    end)
  else
    abrir_menu(dados)
  end
end

M._interno = {
  analisar_fonte = analisar_fonte,
  executar_em_texto = executar_em_texto,
  extrair_tipo_de_hover = extrair_tipo_de_hover,
}

return M
