return {
  -- 1. GITSIGNS: Sinais laterais, blame e ações por bloco no código
  {
    "lewis6991/gitsigns.nvim",
    event = { "BufReadPre", "BufNewFile" },
    config = function()
      local gitsigns = require("gitsigns")

      gitsigns.setup({
        signs = {
          add          = { text = "│" },
          change       = { text = "│" },
          delete       = { text = "_" },
          topdelete    = { text = "‾" },
          changedelete = { text = "~" },
        },
        current_line_blame = false, -- liga/desliga com <leader>gl
        current_line_blame_opts = {
          delay = 300,
          virt_text_pos = "eol",
        },
      })

      -- Tabela centralizada: todo atalho de Git começa com <leader>g.
      -- Pra adicionar um novo, é só acrescentar uma linha aqui.
      local mapas = {
        -- Blocos de alteração (hunks)
        { "<leader>gp", gitsigns.preview_hunk,    "pré-visualizar bloco alterado" },
        { "<leader>gs", gitsigns.stage_hunk,      "adicionar/desfazer stage do bloco (alterna)" },
        { "<leader>gr", gitsigns.reset_hunk,      "descartar alteração do bloco" },

        -- Arquivo inteiro (novo: antes só dava pra fazer isso bloco a bloco)
        { "<leader>gS", gitsigns.stage_buffer,    "adicionar o arquivo inteiro" },
        { "<leader>gR", gitsigns.reset_buffer,    "descartar o arquivo inteiro" },
        { "<leader>gD", gitsigns.diffthis,        "ver diff do arquivo com o índice" },

        -- Autoria / histórico
        { "<leader>gb", gitsigns.blame_line,               "ver quem alterou essa linha" },
        { "<leader>gl", gitsigns.toggle_current_line_blame, "alternar blame inline (ligar/desligar)" },
      }

      for _, mapa in ipairs(mapas) do
        vim.keymap.set("n", mapa[1], mapa[2], { desc = "Git: " .. mapa[3] })
      end

      -- No modo visual, stage/descarte só das linhas selecionadas
      local function nas_linhas(acao)
        return function() acao({ vim.fn.line("."), vim.fn.line("v") }) end
      end
      vim.keymap.set("v", "<leader>gs", nas_linhas(gitsigns.stage_hunk), { desc = "Git: stage das linhas selecionadas" })
      vim.keymap.set("v", "<leader>gr", nas_linhas(gitsigns.reset_hunk), { desc = "Git: descartar as linhas selecionadas" })

      -- Navegação entre alterações do código ( ]c e [c )
      vim.keymap.set("n", "]c", function()
        if vim.wo.diff then return "]c" end
        vim.schedule(function() gitsigns.nav_hunk("next") end)
        return "<Ignore>"
      end, { expr = true, desc = "Ir para próxima alteração Git" })

      vim.keymap.set("n", "[c", function()
        if vim.wo.diff then return "[c" end
        vim.schedule(function() gitsigns.nav_hunk("prev") end)
        return "<Ignore>"
      end, { expr = true, desc = "Ir para alteração Git anterior" })
    end,
  },

  -- 2. DIFFVIEW: ver diffs, histórico e resolver conflitos de merge
  {
    "sindrets/diffview.nvim",
    cmd = { "DiffviewOpen", "DiffviewClose", "DiffviewFileHistory", "DiffviewToggleFiles", "DiffviewFocusFiles", "DiffviewRefresh" },
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      { "<leader>gd", "<cmd>DiffviewOpen<cr>",          desc = "Git: abrir Diff/Conflitos" },
      { "<leader>gq", "<cmd>DiffviewClose<cr>",         desc = "Git: fechar Diffview" },
      { "<leader>gh", "<cmd>DiffviewFileHistory %<cr>", desc = "Git: histórico do arquivo atual" },
      { "<leader>gH", "<cmd>DiffviewFileHistory<cr>",   desc = "Git: histórico do projeto" },
      { "<leader>gh", ":DiffviewFileHistory<cr>", mode = "v", desc = "Git: histórico das linhas selecionadas" },
    },
    config = function()
      local actions = require("diffview.actions")

      require("diffview").setup({
        enhanced_diff_hl = true, -- realce mais claro do que entrou e saiu
        view = {
          -- Conflito: ours | theirs em cima, o arquivo resultante embaixo (largura toda)
          merge_tool = { layout = "diff3_mixed" },
        },
        keymaps = {
          view = {
            -- Conflito sob o cursor (]x / [x pulam entre eles)
            { "n", "<leader>go", actions.conflict_choose("ours"),   { desc = "Git: escolher nossa versão (ours)" } },
            { "n", "<leader>gt", actions.conflict_choose("theirs"), { desc = "Git: escolher versão recebida (theirs)" } },
            { "n", "<leader>ga", actions.conflict_choose("all"),    { desc = "Git: manter todas as versões" } },
            { "n", "<leader>gB", actions.conflict_choose("base"),   { desc = "Git: voltar ao original (base)" } },
            { "n", "<leader>gn", actions.conflict_choose("none"),   { desc = "Git: apagar o trecho em conflito" } },
            -- Todos os conflitos do arquivo de uma vez
            { "n", "<leader>gO", actions.conflict_choose_all("ours"),   { desc = "Git: ours no arquivo todo" } },
            { "n", "<leader>gT", actions.conflict_choose_all("theirs"), { desc = "Git: theirs no arquivo todo" } },
          },
        },
      })
    end,
  },

  -- 3. NEOGIT: painel de status para commit, push/pull, branch, merge, rebase, stash
  {
    "NeogitOrg/neogit",
    cmd = "Neogit",
    dependencies = { "nvim-lua/plenary.nvim", "sindrets/diffview.nvim", "nvim-telescope/telescope.nvim" },
    keys = {
      { "<leader>gg", "<cmd>Neogit<cr>", desc = "Git: painel (status/commit/merge...)" },
    },
    opts = {
      integrations = { diffview = true, telescope = true },
    },
  },

  -- 4. TELESCOPE: listas de branches, commits e stashes
  {
    "nvim-telescope/telescope.nvim",
    keys = {
      { "<leader>gv", function() require("telescope.builtin").git_branches() end, desc = "Git: ver/trocar branches" },
      { "<leader>gc", function() require("telescope.builtin").git_commits() end,  desc = "Git: ver commits" },
      { "<leader>gz", function() require("telescope.builtin").git_stash() end,    desc = "Git: ver stashes" },
    },
  },
}
