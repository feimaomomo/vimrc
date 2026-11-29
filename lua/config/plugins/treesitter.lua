local parsers = {
  "bash",
  "c",
  "cmake",
  "cpp",
  "dart",
  "go",
  "html",
  "java",
  "javascript",
  "lua",
  "markdown",
  "markdown_inline",
  "prisma",
  "python",
  "query",
  "regex",
  "typescript",
  "vim",
  "vimdoc",
  "yaml",
}

return {
  {
    "nvim-treesitter/nvim-treesitter",
    branch = "main",
    lazy = false,
    build = ":TSUpdate",
    config = function()
      local treesitter = require("nvim-treesitter")
      local legacy_root = vim.fn.stdpath("data") .. "/lazy/nvim-treesitter"
      for _, directory in ipairs({ "parser", "parser-info" }) do
        local legacy_path = legacy_root .. "/" .. directory
        if vim.uv.fs_stat(legacy_path) then
          vim.fn.delete(legacy_path, "rf")
        end
      end
      -- Explicitly prepend the managed parser directory so stale parser
      -- binaries left inside a plugin checkout can never shadow it.
      treesitter.setup({
        install_dir = vim.fn.stdpath("data") .. "/site",
      })

      local function parser_failure(message)
        if #vim.api.nvim_list_uis() == 0 then
          vim.api.nvim_err_writeln(message)
          vim.cmd("cquit")
        else
          error(message)
        end
      end

      -- The configured languages and the ones they require, whose parser or
      -- queries are missing. nvim-treesitter itself counts a language as
      -- installed when either one exists, so a lost parser is never rebuilt.
      local function incomplete_languages()
        local specs = require("nvim-treesitter.parsers")
        local has_parser, has_queries = {}, {}
        for _, lang in ipairs(treesitter.get_installed("parsers")) do
          has_parser[lang] = true
        end
        for _, lang in ipairs(treesitter.get_installed("queries")) do
          has_queries[lang] = true
        end
        local missing, seen = {}, {}
        local function visit(lang)
          if seen[lang] then
            return
          end
          seen[lang] = true
          local spec = specs[lang] or {}
          if not has_queries[lang] or (spec.install_info and not has_parser[lang]) then
            table.insert(missing, lang)
          end
          for _, required in ipairs(spec.requires or {}) do
            visit(required)
          end
        end
        for _, lang in ipairs(parsers) do
          visit(lang)
        end
        return missing
      end

      vim.api.nvim_create_user_command("PortableTSInstall", function()
        -- install.sh sets PORTABLE_TS_FORCE=0 only while the build inputs
        -- match its last full build: then only incomplete languages are
        -- (re)built. Otherwise, and when run by hand, every parser is rebuilt.
        local languages = parsers
        if vim.env.PORTABLE_TS_FORCE == "0" then
          languages = incomplete_languages()
          if #languages == 0 then
            return
          end
        end
        local installed = treesitter.install(languages, {
          force = true,
          max_jobs = 4,
          summary = true,
        }):wait(300000)
        if not installed then
          parser_failure("one or more Treesitter parsers failed to install")
        end
      end, { desc = "Install parsers required by this configuration" })

      vim.api.nvim_create_user_command("PortableTSUpdate", function()
        local updated = treesitter.update(parsers, { max_jobs = 4, summary = true }):wait(300000)
        local installed = treesitter.install(parsers, { max_jobs = 4, summary = true }):wait(300000)
        if not updated or not installed then
          parser_failure("one or more Treesitter parsers failed to update")
        end
      end, { desc = "Update parsers required by this configuration" })

      vim.api.nvim_create_autocmd("FileType", {
        group = vim.api.nvim_create_augroup("portable-treesitter", { clear = true }),
        -- Parser names are not always filetypes (bash -> sh, vimdoc -> help).
        pattern = vim.iter(parsers):map(vim.treesitter.language.get_filetypes):flatten():totable(),
        callback = function()
          pcall(vim.treesitter.start)
          vim.bo.indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
        end,
      })
    end,
  },
  {
    "nvim-treesitter/nvim-treesitter-context",
    opts = {
      enable = true,
      max_lines = 0,
      multiline_threshold = 20,
      mode = "cursor",
    },
    keys = {
      {
        "[x",
        function()
          require("treesitter-context").go_to_context()
        end,
        desc = "Go to Treesitter context",
      },
    },
  },
}
