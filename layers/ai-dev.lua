local commands = require("LYRD.layers.commands")
local setup = require("LYRD.shared.setup")
local cmd = require("LYRD.layers.lyrd-commands").cmd
local keyboard = require("LYRD.layers.lyrd-keyboard")

local ai_providers = {
	COPILOT = "copilot",
	CODEIUM = "codeium",
	TABNINE = "tabnine",
}

---@class LYRD.layer.AIDev: LYRD.shared.setup.Module
local L = {
	name = "AI Assistance",
	--- Headless CLI used for one-shot generation. The prompt is appended as the last argument
	--- and the text to process is sent through stdin.
	ai_cli = { "claude", "-p" },
	completion_provider = ai_providers.COPILOT,
	documentation_prompt = [[
	The input is a single code element. Ensure it is well documented by generating or
	updating its documentation annotations to reflect the current code. Do not add or
	modify child elements documentation. Do not change the code itself. Reply with the
	complete updated element only: no explanations and no markdown code fences.
	]],
	commit_message_prompt = [[
Generate a concise git commit message from the diff provided as input. Reply with the
message only: no explanations and no markdown code fences.

Format:
<type>: <optional issue reference> <summary in imperative mood, max 72 chars>

- <what changed and why>
- <what changed and why>

Where <type> is one of: feat, fix, refactor, docs, style, test, chore, perf.

Rules:
	- The summary line must describe the SPECIFIC change, not a category. Bad:
	"Update code". Good: "Add retry logic to S3 upload handler".
	- Each bullet must name the concrete thing that changed (file, function, config key, behavior) and why.
	- If the diff adds something, say what was added. If it removes something, say
	what was removed. If it changes behavior, describe the old vs new behavior.
	- Do NOT use filler like "improve maintainability" or "enhance
	functionality" — be specific about what improved and how.
	- Write in imperative mood ("Add", "Fix", "Remove", not "Added", "Fixed", "Removed").
	- Check for missing issue/ticket references in the commit message. If none are found, check the
	 current branch name for a ticket code and propose it by adding it to the commit
	 message. If no code is found at all, include a comment line at the end requesting the
	 user to provide an "ISSUE NUMBER". Following are some common formats for
	 issue/ticket references:
		- GitHub-style: `<issue-number>-<description>` (e.g. `123-fix-login-bug`)
  		- JIRA-style: `<PROJECT-PREFIX>-<sequence-number>` (e.g. `ABC-456`)
]],
}

--- Runs the configured AI CLI headlessly and returns its output through a callback.
---@param prompt string Instructions for the model
---@param input string Text to process (sent through stdin)
---@param on_done fun(output: string) Called on the main loop with the cleaned output
local function run_ai(prompt, input, on_done)
	local command = vim.list_extend(vim.deepcopy(L.ai_cli), { prompt })
	if vim.fn.executable(command[1]) ~= 1 then
		vim.notify(command[1] .. " is not available in PATH", vim.log.levels.ERROR)
		return
	end
	vim.system(command, { text = true, stdin = input }, function(result)
		vim.schedule(function()
			if result.code ~= 0 then
				vim.notify(
					("AI request failed (%d): %s"):format(result.code, vim.trim(result.stderr or "")),
					vim.log.levels.ERROR
				)
				return
			end
			local output = vim.trim(result.stdout or "")
			-- Strip a wrapping markdown code fence, if the model added one
			local inner = output:match("^```[^\n]*\n(.*)\n```$")
			on_done(inner or output)
		end)
	end)
end

local function sidekick_nvim_env()
	return {
		NVIM = vim.v.servername,
	}
end

--- Treesitter node types that represent documentable elements.
local documentable_node_types = {
	"function_definition",
	"function_declaration",
	"method_definition",
	"method_declaration",
	"class_definition",
	"class_declaration",
	"record_declaration",
	"class_specifier",
	"struct_item",
	"enum_item",
	"impl_item",
	"function_item",
	"interface_declaration",
	"type_alias_declaration",
	"export_statement",
	"lexical_declaration",
	"variable_declaration",
	"field_definition",
}

--- Finds the nearest documentable treesitter node at the cursor and returns its line range.
---@return integer|nil start_line 1-indexed start line
---@return integer|nil end_line 1-indexed end line
local function find_documentable_node_range()
	local node = vim.treesitter.get_node()
	if not node then
		return nil, nil
	end
	local type_set = {}
	for _, t in ipairs(documentable_node_types) do
		type_set[t] = true
	end
	while node do
		if type_set[node:type()] then
			local start_row, _, end_row, _ = node:range()
			return start_row + 1, end_row + 1
		end
		node = node:parent()
	end
	return nil, nil
end

--- Generates documentation for the element at the cursor using treesitter to find its full range.
local function generate_documentation()
	local start_line, end_line = find_documentable_node_range()
	if not start_line or not end_line then
		vim.notify("No documentable element found at cursor", vim.log.levels.WARN)
		return
	end
	local buf = vim.api.nvim_get_current_buf()
	local lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
	vim.notify("Generating documentation...", vim.log.levels.INFO)
	run_ai(L.documentation_prompt, table.concat(lines, "\n"), function(output)
		if output == "" or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		vim.api.nvim_buf_set_lines(buf, start_line - 1, end_line, false, vim.split(output, "\n"))
	end)
end

--- Generates a commit message from the staged diff and inserts it at the top of the current buffer.
local function generate_commit_message()
	local diff = vim.fn.system("git diff --cached")
	if vim.v.shell_error ~= 0 or diff == "" then
		vim.notify("No staged changes found. Stage your changes first.", vim.log.levels.WARN)
		return
	end
	local buf = vim.api.nvim_get_current_buf()
	vim.notify("Generating commit message...", vim.log.levels.INFO)
	run_ai(L.commit_message_prompt, diff, function(output)
		if output == "" or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		vim.api.nvim_buf_set_lines(buf, 0, 0, false, vim.split(output, "\n"))
	end)
end

function L.plugins()
	setup.plugin({

		{
			"zbirenbaum/copilot.lua",
			--- Only gets loaded if completion provider is copilot
			enabled = L.completion_provider == ai_providers.COPILOT,
			opts = {
				suggestion = {
					enabled = true,
					auto_trigger = L.completion_provider == ai_providers.COPILOT,
					hide_during_completion = true,
					debounce = 75,
					keymap = L.completion_provider == ai_providers.COPILOT and {
						accept = false, -- Mapped manually to avoid expr mapping bug with special keys
						accept_word = keyboard.ai_keys.accept_word,
						accept_line = keyboard.ai_keys.accept_line,
						next = keyboard.ai_keys.next,
						prev = keyboard.ai_keys.prev,
						dismiss = keyboard.ai_keys.clear,
					} or {},
				},
			},
			cmd = "Copilot",
			event = "InsertEnter",
		},
		{
			"Exafunction/codeium.nvim",
			--- Only gets loaded if completion provider is codeium
			enabled = L.completion_provider == ai_providers.CODEIUM,
			opts = {
				virtual_text = {
					enabled = true,
					manual = false,
					filetypes = {},
					default_filetype_enabled = true,
					idle_delay = 75,
					virtual_text_priority = 65535,
					map_keys = true,
					accept_fallback = keyboard.ai_keys.accept,
					key_bindings = {
						accept = keyboard.ai_keys.accept,
						accept_word = keyboard.ai_keys.accept_word,
						accept_line = keyboard.ai_keys.accept_line,
						clear = keyboard.ai_keys.clear,
						next = keyboard.ai_keys.next,
						prev = keyboard.ai_keys.prev,
					},
				},
				enable_cmp_source = true,
			},
			dependencies = {
				"nvim-lua/plenary.nvim",
			},
		},
		{
			"codota/tabnine-nvim",
			--- Only gets loaded if completion provider is tabnine
			enabled = L.completion_provider == ai_providers.TABNINE,
			opts = {
				disable_auto_comment = true,
				accept_keymap = keyboard.ai_keys.accept,
				dismiss_keymap = keyboard.ai_keys.clear,
				debounce_ms = 800,
				suggestion_color = { gui = "#808080", cterm = 244 },
				exclude_filetypes = { "TelescopePrompt", "NvimTree" },
				log_file_path = nil, -- absolute path to Tabnine log file
				ignore_certificate_errors = false,
			},
			main = "tabnine",
			build = "./dl_binaries.sh",
		},
		{
			"tzachar/cmp-tabnine",
			--- Only gets loaded if completion provider is tabnine
			enabled = L.completion_provider == ai_providers.TABNINE,
			build = "./install.sh",
			dependencies = {
				"hrsh7th/nvim-cmp",
				"codota/tabnine-nvim",
			},
		},
		{
			"folke/sidekick.nvim",
			opts = {
				-- add any options here
				cli = {
					mux = {
						backend = "tmux",
						enabled = true,
					},
					tools = {
						claude = { env = sidekick_nvim_env() },
						codex = { env = sidekick_nvim_env() },
						copilot = { env = sidekick_nvim_env() },
					},
				},
				nes = {
					enabled = false,
				},
				-- This is explicit mappings in options for sidekick
				keys = {
					{
						"<tab>",
						function()
							-- if there is a next edit, jump to it, otherwise apply it if any
							if not require("sidekick").nes_jump_or_apply() then
								return "<Tab>" -- fallback to normal tab
							end
						end,
						expr = true,
						desc = "Goto/Apply Next Edit Suggestion",
					},
				},
			},
		},
	})
end

function L.settings()
	-- Manual accept mapping for copilot to avoid expr mapping bug that inserts raw keycodes
	if L.completion_provider == ai_providers.COPILOT then
		vim.keymap.set("i", keyboard.ai_keys.accept, function()
			local ok, suggestion = pcall(require, "copilot.suggestion")
			if ok and suggestion.is_visible() then
				suggestion.accept()
			else
				local key = vim.api.nvim_replace_termcodes(keyboard.ai_keys.accept, true, false, true)
				vim.api.nvim_feedkeys(key, "n", false)
			end
		end, { desc = "[copilot] accept suggestion", silent = true })
	end
	commands.implement("gitcommit", {
		{ cmd.LYRDAIGenerateDocumentation, generate_commit_message },
	})
	commands.implement("*", {
		{ cmd.LYRDSmartCoder, ":Sidekick cli prompt" },
		{ cmd.LYRDAIGenerateDocumentation, generate_documentation },
		{ cmd.LYRDAIAssistant, ":Sidekick cli toggle" },
		{ cmd.LYRDAICli, ":Sidekick cli toggle" },
		{ cmd.LYRDAICliSelect, ":Sidekick cli select" },
		{ cmd.LYRDAICliPrompt, ":Sidekick cli prompt" },
		{ cmd.LYRDAIAsk, ":Sidekick cli prompt" },
		{ cmd.LYRDAIEdit, ":Sidekick cli prompt" },
	})
end

return L
