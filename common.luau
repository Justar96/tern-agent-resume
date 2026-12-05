-- Shared by host.luau and window.luau: settings, the agent table, command-line
-- parsing, resume command building, the session lookup script and the record
-- store in tern.kv.

local M = {}

M.CONFIG = {
	-- Bring back agents a restart interrupted (herdr's resume_agents_on_restore).
	-- With false nothing is typed for you, and a toast points at the palette.
	auto_resume = true,
	-- Host half: how long a restored shell's first prompt stands before the
	-- resume command is typed into it. Tern's own reopen of omp and ACP chats
	-- happens within that time.
	prompt_settle_ms = 400,
	-- Host half: how long to wait for that first prompt before typing anyway.
	prompt_wait_ms = 30000,
	-- Window half: how long after a window starts to look for agents whose pane
	-- did not come back, so that hosts and restored panes have reported in.
	restore_delay_ms = 4000,
	-- Window half: how long a new tab's shell gets before the command is typed.
	type_delay_ms = 900,
	-- How long after its pane closes a record is settled. When Tern is going
	-- down with the machine the timer never fires, so the record survives.
	close_grace_ms = 10000,
	-- Exit statuses that mean the user quit the agent. Any other status keeps the
	-- record, so the agent can be resumed from the widget or the palette.
	clean_exit = { [0] = true, [130] = true },
	-- Forget records older than this many days.
	max_age_days = 7,
	-- Other names you launch agents by: alias or wrapper -> agent key below.
	aliases = { cc = "claude" },
}

M.KV = "agents"

-- Pane ids below this are this machine's; a remote host's carry its tag above it.
M.LOCAL_LIMIT = 2 ^ 44

local function set(list)
	local s = {}
	for _, v in ipairs(list) do s[v] = true end
	return s
end

-- One entry per agent CLI.
--   value       flags whose next word is their value (so it isn't taken for a prompt)
--   variadic    flags that take every following word up to the next flag
--   optvalue    flags whose next word is their value unless it is a flag
--   strip       flags dropped before resuming -> how many values they take (0, 1, "opt")
--   id_flags    stripped flags whose value names a session
--   fork_flags  flags that make the run a new session, whatever id it names
--   oneshot     flags that make the run non-interactive or sessionless: not tracked
--   oneshot_values  the same, for only some values of a flag
--   subcommands first words that are not an interactive session: not tracked
--   session_sub a subcommand that resumes, whose next word is the id (codex resume ID)
--   fork_sub    a subcommand that forks a session into a new one (codex fork ID)
--   capture     flags whose value the session lookup needs -> the name it goes by
--   positional  "drop" (a prompt) or "keep" (a project directory)
--   resolver    true when the lookup script can find its session id on disk
--   native      true when Tern itself reopens its sessions: never typed for you
--   resume(prefix, flags, id, path) -> command line
local AGENTS = {}

local function q(s: string): string
	if s:match("^[%w%-%._/:@%+=,]+$") then return s end
	return "'" .. s:gsub("'", "'\\''") .. "'"
end
M.quote = q

-- Claude Code 2.1
AGENTS.claude = {
	value = set({ "--agent", "--agents", "--append-system-prompt", "--append-system-prompt-file",
		"--autocompact", "--debug-file", "--effort", "--environment", "--fallback-model",
		"--json-schema", "--max-budget-usd", "--model", "--name", "-n", "--permission-mode",
		"--permission-prompts", "--plugin-dir", "--plugin-url",
		"--remote-control-session-name-prefix", "--setting-sources", "--settings",
		"--system-prompt", "--system-prompt-file", "--system-prompt-snapshot" }),
	variadic = set({ "--add-dir", "--allowedTools", "--allowed-tools", "--betas",
		"--disallowedTools", "--disallowed-tools", "--file", "--mcp-config", "--tools" }),
	optvalue = set({ "-d", "--debug", "--prompt-suggestions", "--remote-control", "-w", "--worktree" }),
	strip = { ["--resume"] = "opt", ["-r"] = "opt", ["--continue"] = 0, ["-c"] = 0,
		["--session-id"] = 1, ["--fork-session"] = 0, ["--from-pr"] = "opt", ["--teleport"] = "opt" },
	id_flags = set({ "--resume", "-r", "--session-id" }),
	fork_flags = set({ "--fork-session" }),
	oneshot = set({ "-p", "--print", "-v", "--version", "-h", "--help", "--bg", "--background",
		"--desktop", "--cloud", "--no-session-persistence", "--output-format", "--input-format" }),
	subcommands = set({ "accept-program", "agents", "attach", "auth", "auto-mode", "config",
		"doctor", "gateway", "import", "install", "login", "logout", "logs", "mcp",
		"migrate-installer", "plugin", "plugins", "purge", "respawn", "rm", "setup-token", "stop",
		"kill", "ultrareview", "update", "upgrade" }),
	positional = "drop",
	resolver = true,
	resume = function(prefix, flags, id, _path)
		return prefix .. flags .. (if id then " --resume " .. q(id) else " --continue")
	end,
}

-- Codex CLI 0.173
AGENTS.codex = {
	value = set({ "-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env",
		"-m", "--model", "--local-provider", "-p", "--profile", "-s", "--sandbox", "-C", "--cd",
		"--add-dir", "-a", "--ask-for-approval" }),
	-- An image belongs to the first prompt, which a resume does not send again.
	strip = { ["--last"] = 0, ["--all"] = 0, ["--include-non-interactive"] = 0,
		["-i"] = 1, ["--image"] = 1 },
	id_flags = {},
	oneshot = set({ "-h", "--help", "-V", "--version" }),
	subcommands = set({ "agents", "exec", "e", "review", "login", "logout", "mcp", "mcp-server",
		"plugin", "app-server", "remote-control", "completion", "update", "doctor", "sandbox",
		"debug", "apply", "a", "queue", "archive", "delete", "migrate-rollouts", "migrate-nfs-db",
		"unarchive", "cloud", "exec-server", "features", "help" }),
	session_sub = "resume",
	fork_sub = "fork",
	capture = { ["-C"] = "workdir", ["--cd"] = "workdir" },
	positional = "drop",
	resolver = true,
	resume = function(prefix, flags, id, _path)
		return prefix .. " resume" .. flags .. (if id then " " .. q(id) else " --last")
	end,
}

-- pi 1.8
AGENTS.pi = {
	value = set({ "--provider", "--model", "--api-key", "--system-prompt", "--append-system-prompt",
		"--session-dir", "--agent-dir", "--name", "-n", "--models", "--tools", "-t",
		"--exclude-tools", "-xt", "--thinking", "--extension", "-e", "--skill",
		"--prompt-template", "--theme", "--use-theme", "--tui-mode", "--mode" }),
	strip = { ["--continue"] = 0, ["-c"] = 0, ["--resume"] = 0, ["-r"] = 0, ["--session"] = 1,
		["--session-id"] = 1, ["--fork"] = 1 },
	id_flags = set({ "--session", "--session-id" }),
	fork_flags = set({ "--fork" }),
	oneshot = set({ "-p", "--print", "-h", "--help", "-v", "--version", "--export",
		"--list-models", "--no-session" }),
	oneshot_values = { ["--mode"] = set({ "json", "rpc", "rpc-ui" }) },
	subcommands = set({ "install", "remove", "uninstall", "update", "list", "config", "auth", "mcp" }),
	capture = { ["--session-dir"] = "session_dir", ["--agent-dir"] = "agent_dir" },
	positional = "drop",
	resolver = true,
	resume = function(prefix, flags, id, path)
		local ref = path or id
		return prefix .. flags .. (if ref then " --session " .. q(ref) else " --continue")
	end,
}

-- omp (oh-my-pi). Tern reopens omp chats itself after a restart (the reopen
-- hook), so it is tracked and offered in the palette but never typed for you.
AGENTS.omp = {
	value = set({ "--model", "--goal", "--provider", "--profile", "--mode", "--session-dir",
		"--models", "--service-tier", "--api-key", "--system-prompt", "--append-system-prompt",
		"--thinking", "--extension", "-e", "--skill", "--theme" }),
	strip = { ["--continue"] = 0, ["-c"] = 0, ["--resume"] = "opt", ["-r"] = "opt",
		["--restore"] = 1, ["--session"] = 1, ["--fork"] = 1, ["--from-claude"] = 0,
		["--from-codex"] = 0 },
	id_flags = set({ "--resume", "-r", "--restore", "--session" }),
	fork_flags = set({ "--fork" }),
	oneshot = set({ "-p", "--print", "-h", "--help", "-v", "--version", "--export",
		"--list-models", "--no-session" }),
	oneshot_values = { ["--mode"] = set({ "json", "rpc", "rpc-ui" }) },
	subcommands = set({ "update", "install", "remove", "uninstall", "plugin", "config", "auth",
		"mcp", "list" }),
	positional = "drop",
	resolver = false,
	native = true,
	resume = function(prefix, flags, id, _path)
		return prefix .. flags .. (if id then " --resume=" .. q(id) else " --continue")
	end,
}

-- opencode 2
AGENTS.opencode = {
	value = set({ "-m", "--model", "--agent", "--port", "--hostname", "--log-level", "--server" }),
	strip = { ["-c"] = 0, ["--continue"] = 0, ["-s"] = 1, ["--session"] = 1, ["--prompt"] = 1,
		["--fork"] = 0 },
	id_flags = set({ "-s", "--session" }),
	fork_flags = set({ "--fork" }),
	oneshot = set({ "-h", "--help", "-v", "--version", "--completions", "--wizard" }),
	subcommands = set({ "run", "serve", "web", "auth", "models", "upgrade", "update", "mcp",
		"agent", "github", "export", "import", "stats", "acp", "api", "debug", "uninstall",
		"session", "attach", "plugin", "mini", "service", "reload", "pair" }),
	positional = "keep", -- opencode [project]
	resolver = false,
	resume = function(prefix, flags, id, _path)
		return prefix .. flags .. (if id then " --session " .. q(id) else " --continue")
	end,
}

AGENTS.copilot = {
	value = set({ "--model", "--add-dir", "--allow-tool", "--deny-tool", "--agent", "--log-dir",
		"--log-level", "--config-dir" }),
	strip = { ["--continue"] = 0, ["--resume"] = "opt" },
	id_flags = set({ "--resume" }),
	oneshot = set({ "-p", "--prompt", "-h", "--help", "-v", "--version" }),
	subcommands = set({ "help", "login", "logout", "update" }),
	positional = "drop",
	resolver = false,
	resume = function(prefix, flags, id, _path)
		return prefix .. flags .. (if id then " --resume=" .. q(id) else " --continue")
	end,
}

AGENTS.gemini = {
	value = set({ "-m", "--model", "--approval-mode", "--include-directories", "-e", "--extensions" }),
	strip = { ["--resume"] = "opt", ["-r"] = "opt" },
	id_flags = set({ "--resume", "-r" }),
	oneshot = set({ "-p", "--prompt", "-h", "--help", "-v", "--version", "--list-sessions" }),
	subcommands = set({ "mcp", "extensions", "update" }),
	positional = "drop",
	resolver = false,
	resume = function(prefix, flags, id, _path)
		return prefix .. flags .. " --resume " .. q(id or "latest")
	end,
}

M.AGENTS = AGENTS

-- Inline variables (CLAUDE_CONFIG_DIR=… claude) the session lookup reads.
-- Other variables stay in the command line and are stored nowhere else.
local DIR_ENV = set({ "CLAUDE_CONFIG_DIR", "CODEX_HOME", "PI_CODING_AGENT_DIR",
	"PI_CODING_AGENT_SESSION_DIR" })

-- Parsing ---------------------------------------------------------------------

-- Longer lines are skipped: nobody types that many flags for an agent.
local MAX_LINE = 16384

-- Splits a shell line into words, keeping each word's raw text. Returns nil for
-- anything beyond one simple command (pipes, lists, redirections, substitutions).
local function tokenize(line: string)
	local toks = {}
	local i, n = 1, #line
	while true do
		local at = line:find("%S", i)
		if not at then break end
		i = at
		local start, parts = i, {}
		while i <= n do
			local c = line:sub(i, i)
			if c == "\n" then
				return nil
			elseif c:find("%s") then
				break
			elseif c == "'" then
				local j = line:find("'", i + 1, true)
				if not j then return nil end
				table.insert(parts, line:sub(i + 1, j - 1))
				i = j + 1
			elseif c == '"' then
				local j = i + 1
				while true do
					local stop = line:find('[\\"]', j)
					if not stop then return nil end
					if line:sub(stop, stop) == '"' then
						j = stop
						break
					end
					j = stop + 2
				end
				local inner = line:sub(i + 1, j - 1)
				if inner:find("`", 1, true) or inner:find("$(", 1, true) then return nil end
				table.insert(parts, (inner:gsub('\\(["\\$`])', "%1")))
				i = j + 1
			elseif c == "\\" then
				table.insert(parts, line:sub(i + 1, i + 1))
				i += 2
			elseif c:find("[;&|<>()`]") or line:sub(i, i + 1) == "$(" then
				return nil
			else
				-- A run of plain characters (a lone $ starts one too).
				local j = line:find("[%s'\"\\;&|<>()`$]", i + 1) or (n + 1)
				table.insert(parts, line:sub(i, j - 1))
				i = j
			end
		end
		table.insert(toks, { raw = line:sub(start, i - 1), v = table.concat(parts) })
	end
	return toks
end
M.tokenize = tokenize

local function agentOf(word: string): string?
	local name = (word:match("[^/\\]+$") or word):lower():gsub("%.exe$", ""):gsub("%.cmd$", "")
	name = M.CONFIG.aliases[name] or name
	if AGENTS[name] then return name end
	return nil
end

-- Looks at a line's first words for an agent's name, so that only agent
-- command lines are tokenized.
local function mayBeAgent(line: string): boolean
	if #line > MAX_LINE then return false end
	local seen = 0
	for word in line:gmatch("%S+") do
		seen += 1
		if seen > 16 then break end
		if agentOf((word:gsub("[\"']", ""))) then return true end
	end
	return false
end

export type Parsed = {
	agent: string,
	prefix: string, -- env assignments and the program, as typed
	flags: string, -- kept flags (leading space each), as typed
	id: string?,
	dirs: { [string]: string }, -- what the session lookup needs to find its files
	workdir: string?, -- the agent's own working directory flag (codex -C)
}

local function isFlag(v: string): boolean
	return v:sub(1, 1) == "-" and #v > 1
end

local function parseTokens(toks): Parsed?
	local i, dirs, prefix = 1, {}, {}
	while toks[i] do
		local name, val = toks[i].v:match("^([%a_][%w_]*)=(.*)$")
		if name then
			if DIR_ENV[name] then dirs[name] = val end
			table.insert(prefix, toks[i].raw)
			i += 1
		elseif toks[i].v == "exec" or toks[i].v == "command" or toks[i].v == "env" then
			table.insert(prefix, toks[i].raw)
			i += 1
		else
			break
		end
	end
	if not toks[i] then return nil end
	local agent = agentOf(toks[i].v)
	if not agent then return nil end
	table.insert(prefix, toks[i].raw)
	local def = AGENTS[agent]
	local value, variadic, optvalue = def.value or {}, def.variadic or {}, def.optvalue or {}
	local capture, forkFlags = def.capture or {}, def.fork_flags or {}

	local kept, positional, id, forked, workdir = {}, {}, nil, false, nil
	local j = i + 1
	while j <= #toks do
		local t = toks[j]
		local v = t.v
		local flag = isFlag(v)
		local name = if flag then (v:match("^(%-%-?[^=]+)=") or v) else v
		local inline = if flag and name ~= v then v:sub(#name + 2) else nil
		local nextTok = toks[j + 1]
		if v == "--" then
			for k = j + 1, #toks do table.insert(positional, toks[k]) end
			break
		elseif flag and def.oneshot[name] then
			return nil
		elseif flag and def.strip[name] ~= nil then
			local n, val = def.strip[name], inline
			if val == nil and nextTok and (n == 1 or (n == "opt" and not isFlag(nextTok.v))) then
				val = nextTok.v
				j += 1
			end
			if def.id_flags[name] and val and val ~= "" then id = val end
			if forkFlags[name] then forked = true end
		elseif flag then
			table.insert(kept, t.raw)
			local val = inline
			if val == nil then
				if variadic[name] then
					while toks[j + 1] and not isFlag(toks[j + 1].v) do
						val = val or toks[j + 1].v
						table.insert(kept, toks[j + 1].raw)
						j += 1
					end
				elseif nextTok and (value[name] or (optvalue[name] and not isFlag(nextTok.v))) then
					val = nextTok.v
					table.insert(kept, nextTok.raw)
					j += 1
				end
			end
			local only = def.oneshot_values and def.oneshot_values[name]
			if only and val and only[val] then return nil end
			if capture[name] and val then
				if capture[name] == "workdir" then
					workdir = val
				elseif capture[name] == "session_dir" then
					dirs.AR_SESSION_DIR = val
				elseif capture[name] == "agent_dir" then
					dirs.AR_AGENT_DIR = val
				end
			end
		else
			table.insert(positional, t)
		end
		j += 1
	end

	if positional[1] then
		local first = positional[1].v
		if def.session_sub and first == def.session_sub then
			if positional[2] then id = positional[2].v end
			positional = {} -- whatever follows the id is a prompt
		elseif def.fork_sub and first == def.fork_sub then
			forked = true
			positional = {}
		elseif def.subcommands[first] then
			return nil
		end
	end
	if forked then id = nil end -- the new session's id is not the one named
	if def.positional == "keep" then
		for _, t in ipairs(positional) do table.insert(kept, t.raw) end
	end

	local flags = ""
	for _, raw in ipairs(kept) do flags ..= " " .. raw end
	return { agent = agent, prefix = table.concat(prefix, " "), flags = flags, id = id,
		dirs = dirs, workdir = workdir }
end

local memo: { [string]: any } = {}
local memoSize = 0

-- What an agent command line runs, or nil when it isn't an interactive agent
-- session. Results are cached and shared, so callers must not change them.
function M.parse(line: string): Parsed?
	local hit = memo[line]
	if hit ~= nil then return hit or nil end
	local parsed = nil
	if mayBeAgent(line) then
		local toks = tokenize(line)
		if toks and #toks > 0 then parsed = parseTokens(toks) end
	end
	if memoSize >= 256 then
		memo, memoSize = {}, 0
	end
	memo[line] = parsed or false
	memoSize += 1
	return parsed
end

-- The command that brings a record's agent back into its session.
function M.resumeLine(rec): string?
	local p = M.parse(rec.line)
	if not p then return nil end
	-- Nothing was said in its session, so there is nothing to resume: start it again.
	if rec.empty then return p.prefix .. p.flags end
	return AGENTS[p.agent].resume(p.prefix, p.flags, rec.id or p.id, rec.path)
end

-- Paths -----------------------------------------------------------------------

-- A WSL share path (\\wsl.localhost\Distro\home\me, or \\wsl$\…) -> "Distro", "/home/me".
function M.wslPath(cwd: string): (string?, string?)
	local distro, rest = cwd:match("^\\\\wsl%.localhost\\([^\\]+)(.*)$")
	if not distro then distro, rest = cwd:match("^\\\\wsl%$\\([^\\]+)(.*)$") end
	if not distro then return nil, nil end
	rest = rest:gsub("\\", "/")
	if rest == "" then rest = "/" end
	return distro, rest
end

local function trimPath(p: string): string
	local t = p:gsub("[/\\]+$", "")
	return if t == "" then p else t
end

function M.samePath(a: string?, b: string?): boolean
	if not a or not b or a == "" or b == "" then return false end
	return trimPath(a) == trimPath(b)
end

function M.isLocal(pane: number): boolean
	return pane < M.LOCAL_LIMIT
end

-- The path to give cd in the pane's shell: inside WSL, the Linux path.
function M.shellPath(cwd: string): string
	local _, linux = M.wslPath(cwd)
	return linux or cwd
end

-- Describing a record ---------------------------------------------------------

function M.folder(cwd: string?): string
	if not cwd or cwd == "" then return "?" end
	local p = trimPath(M.shellPath(cwd))
	return p:match("[^/\\]+$") or p
end

function M.label(rec): string
	local where = M.folder(rec.cwd)
	if rec.host and rec.host ~= "local" then where ..= " @ " .. rec.host end
	return rec.agent .. " · " .. where
end

function M.ago(t: number?): string
	if not t then return "?" end
	local s = os.time() - t
	if s < 90 then return "just now" end
	if s < 5400 then return string.format("%d min ago", s // 60) end
	if s < 172800 then return string.format("%d h ago", s // 3600) end
	return string.format("%d d ago", s // 86400)
end

-- Which conversation a record would come back in, in a few words.
function M.sessionName(rec): string
	if rec.empty then return "new conversation" end
	if rec.id then return tostring(rec.id):sub(1, 8) end
	return "latest conversation"
end

-- Where a record stands, and the tone to show it in.
function M.status(rec): (string, string)
	local session = M.sessionName(rec)
	if rec.state == "running" then
		return "running · " .. session, "ok"
	elseif rec.state == "resuming" then
		return "coming back · " .. session, "muted"
	elseif rec.state == "interrupted" then
		return "stopped by a restart " .. M.ago(rec.interrupted or rec.started) .. " · " .. session, "warn"
	end
	local how = if rec.exit ~= nil then "ended with status " .. tostring(rec.exit) else "ended"
	return how .. " " .. M.ago(rec.ended or rec.started) .. " · " .. session, "error"
end

-- Records ---------------------------------------------------------------------
--
-- { [paneKey] = record }, shared by both halves and every window. A record:
--   pane, agent, line, cwd, host ("local" or a remote host's name), dirs, workdir
--   state     "running", "interrupted" (a restart ended it and it was not brought
--             back), "resuming" (a window is opening it a new tab: by, claimed)
--             or "exited" (it ended by itself: exit)
--   id, path  its session, once known; resolved: when it was last looked up
--   empty     true while that session is one nothing has been said in
--   started, ended, interrupted   times (os.time)
--   resumed   how many times it was brought back
--   prev      { id, path, line } of the session a fresh start of the agent replaced
--   closing   when its pane went away; dropping: a person closed it
--   window, tab, session   where a window last saw it, to open it there again

function M.key(pane: number): string
	return string.format("%.0f", pane)
end

function M.load(): { [string]: any }
	local ok, v = pcall(tern.kv.get, M.KV)
	if ok and type(v) == "table" then return v end
	if not ok then tern.log.warn("agent-resume: could not read records", v) end
	return {}
end

-- Called after each write of the records from this half, to redraw what it shows.
M.onChange = nil :: (() -> ())?

function M.save(recs)
	local ok, err = pcall(tern.kv.set, M.KV, recs)
	if not ok then
		tern.log.warn("agent-resume: could not save records", err)
		return
	end
	if M.onChange then pcall(M.onChange) end
end

-- Changes one record. fn gets the record (or nil) and returns the new one (nil
-- deletes it); a second result of false says nothing changed, so nothing is written.
function M.update(pane: number, fn: (any) -> (any, boolean?))
	local recs = M.load()
	local k = M.key(pane)
	local before = recs[k]
	local after, dirty = fn(before)
	if dirty == false or (after == nil and before == nil) then return end
	recs[k] = after
	M.save(recs)
end

export type Seen = {
	pane: number,
	line: string,
	cwd: string?,
	host: string?,
	started: number?,
	window: string?,
	tab: string?,
	session: string?,
}

-- An agent command line started in a pane. Returns the record, and "fresh" when
-- the agent came back in a new conversation over one a restart had interrupted.
function M.track(seen: Seen): (any, string?)
	local parsed = M.parse(seen.line)
	if not parsed or not seen.cwd or seen.cwd == "" then return nil, nil end
	local out, note = nil, nil
	M.update(seen.pane, function(old)
		local same = old ~= nil and old.state == "running" and old.line == seen.line
		local rec = {
			pane = seen.pane,
			agent = parsed.agent,
			line = seen.line,
			cwd = seen.cwd,
			dirs = parsed.dirs,
			workdir = parsed.workdir,
			host = seen.host or "local",
			state = "running",
			id = (same and old.id) or parsed.id,
			path = if same then old.path else nil,
			empty = if same then old.empty else nil,
			started = if same then old.started else (seen.started or os.time()),
			resolved = if same then old.resolved else nil,
			resumed = if same then old.resumed else nil,
			prev = if same then old.prev else nil,
			window = seen.window or (if same then old.window else nil),
			tab = seen.tab or (if same then old.tab else nil),
			session = seen.session or (if same then old.session else nil),
		}
		if old and not same and (old.state == "interrupted" or old.state == "resuming")
			and old.agent == rec.agent and old.id and not old.empty and not parsed.id then
			rec.prev = { id = old.id, path = old.path, line = old.line }
			note = "fresh"
		end
		out = rec
		return rec
	end)
	return out, note
end

-- The agent's command ended in the pane. A clean quit forgets the record; any
-- other status (a crash) keeps it for a later resume. Returns the record's state.
function M.finished(pane: number, status: number, line: string?): string?
	local state = nil
	M.update(pane, function(rec)
		if not rec or rec.state ~= "running" then return rec, false end
		if line and rec.line ~= line then return rec, false end
		if M.CONFIG.clean_exit[status] then return nil end
		rec.state, rec.exit, rec.ended = "exited", status, os.time()
		-- A resume that fails at once names a session the agent no longer has.
		if (rec.resumed or 0) > 0 and rec.ended - (rec.started or 0) < 20 then
			rec.id, rec.path = nil, nil
		end
		state = rec.state
		return rec
	end)
	return state
end

-- What becomes of a record whose pane has been gone past the grace period. A
-- pane a person closed is forgotten; one that died keeps its record.
function M.settleClosed(rec)
	if rec.dropping then return nil end
	rec.closing = nil
	if rec.state == "running" then
		rec.state, rec.ended = "exited", os.time()
	end
	return rec
end

-- The pane went away. Settle its record a little later, so that a Tern going
-- down with the machine doesn't forget everything it was running.
function M.closed(pane: number, deliberate: boolean)
	local stamp = nil
	M.update(pane, function(rec)
		if not rec then return nil, false end
		rec.closing = os.time()
		if deliberate then rec.dropping = true end
		stamp = rec.closing
		return rec
	end)
	if not stamp then return end
	tern.timer(M.CONFIG.close_grace_ms, function()
		local ok, err = pcall(M.update, pane, function(rec)
			if not rec or rec.closing ~= stamp then return rec, false end
			return M.settleClosed(rec)
		end)
		if not ok then tern.log.warn("agent-resume: close", err) end
	end)
end

-- Session lookup --------------------------------------------------------------

-- Finds the session files an agent wrote for a directory since a time, newest
-- first, one "<id>\t<path>" per line. For Claude Code it also prints the
-- sessions its running processes report, as
-- "<id>\t<path or ->\t<start time in ms>". It runs on the machine (or WSL
-- distro) the agent runs on, read from stdin by sh -s. Args: agent, cwd, a UTC
-- stamp as touch -t takes it, then NAME=value pairs saying where the agent
-- keeps its files.
M.RESOLVER = ([==[
agent=$1; cwd=$2; ts=$3; shift 3
for kv in "$@"; do
  case $kv in
    CLAUDE_CONFIG_DIR=*|CODEX_HOME=*|PI_CODING_AGENT_DIR=*|PI_CODING_AGENT_SESSION_DIR=*|AR_SESSION_DIR=*|AR_AGENT_DIR=*) export "$kv" ;;
  esac
done
tilde() {
  case $1 in
    "~") printf %s "$HOME" ;;
    "~/"*) printf %s "$HOME/${1#??}" ;;
    '$HOME'*) printf %s "$HOME${1#?????}" ;;
    '${HOME}'*) printf %s "$HOME${1#???????}" ;;
    *) printf %s "$1" ;;
  esac
}
case $cwd in
  "~"*|'$HOME'*|'${HOME}'*|*/../*|*/..|*/./*|*/.)
    cwd=$(tilde "$cwd"); cwd=$(cd "$cwd" 2>/dev/null && pwd -L) || exit 0 ;;
esac
# The shell reports the path it was given; an agent may know the directory by
# the path behind its symlinks.
phys=$(cd "$cwd" 2>/dev/null && pwd -P) || phys=
[ "$phys" != "$cwd" ] || phys=
stamp=$(mktemp) || exit 1
trap 'rm -f "$stamp"' EXIT
TZ=UTC0 touch -t "$ts" "$stamp" || exit 1
newest() { find "$1" $2 -type f -name "$3" ! -name 'agent-*' -newer "$stamp" -exec ls -t {} + 2>/dev/null; }
header_has_cwd() {
  h=$(head -c 16384 "$1" | head -n 1)
  printf %s "$h" | grep -qF "\"cwd\":\"$cwd\"" && return 0
  [ -n "$phys" ] && printf %s "$h" | grep -qF "\"cwd\":\"$phys\""
}
case $agent in
claude)
  root=$(tilde "${CLAUDE_CONFIG_DIR:-$HOME/.claude}")
  for c in "$cwd" "$phys"; do
    [ -n "$c" ] || continue
    dir="$root/projects/$(printf %s "$c" | sed 's/[^A-Za-z0-9]/-/g')"
    # A running Claude Code says which session is its own and when it started;
    # "-" for the file: nothing has been said in it yet.
    for f in "$root"/sessions/*.json; do
      [ -f "$f" ] || continue
      grep -qF "\"cwd\":\"$c\"" "$f" || continue
      id=$(sed -n 's/.*"sessionId":"\([^"]*\)".*/\1/p' "$f" | head -n 1)
      at=$(sed -n 's/.*"startedAt":\([0-9]*\).*/\1/p' "$f" | head -n 1)
      [ -n "$id" ] && [ -n "$at" ] || continue
      if [ -f "$dir/$id.jsonl" ]; then p="$dir/$id.jsonl"; else p=-; fi
      printf '%s\t%s\t%s\n' "$id" "$p" "$at"
    done
    [ -d "$dir" ] || continue
    newest "$dir" "-maxdepth 1" '*.jsonl' | while IFS= read -r f; do
      b=${f##*/}; printf '%s\t%s\n' "${b%.jsonl}" "$f"
    done | head -n 20
  done ;;
codex)
  root="$(tilde "${CODEX_HOME:-$HOME/.codex}")/sessions"
  [ -d "$root" ] || exit 0
  newest "$root" "" 'rollout-*.jsonl' | while IFS= read -r f; do
    header_has_cwd "$f" || continue
    b=${f##*/}; b=${b%.jsonl}
    printf '%s\t%s\n' "$(printf %s "$b" | tail -c 36)" "$f"
  done | head -n 20 ;;
pi)
  if [ -n "${AR_SESSION_DIR:-$PI_CODING_AGENT_SESSION_DIR}" ]; then
    dir=$(tilde "${AR_SESSION_DIR:-$PI_CODING_AGENT_SESSION_DIR}")
    case $dir in /*) ;; *) dir="$cwd/$dir" ;; esac
    [ -d "$dir" ] || exit 0
    newest "$dir" "-maxdepth 2" '*.jsonl' | while IFS= read -r f; do
      header_has_cwd "$f" || continue
      b=${f##*/}; b=${b%.jsonl}; printf '%s\t%s\n' "${b#*_}" "$f"
    done | head -n 20
  else
    root=$(tilde "${AR_AGENT_DIR:-${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}}")
    case $root in /*) ;; *) root="$cwd/$root" ;; esac
    for c in "$cwd" "$phys"; do
      [ -n "$c" ] || continue
      dir="$root/sessions/--$(printf %s "$c" | sed 's#^[/\\]##; s#[/\\:]#-#g')--"
      [ -d "$dir" ] || continue
      newest "$dir" "-maxdepth 1" '*.jsonl' | while IFS= read -r f; do
        b=${f##*/}; b=${b%.jsonl}; printf '%s\t%s\n' "${b#*_}" "$f"
      done | head -n 20
    done
  fi ;;
esac
]==]):gsub("\r", "")

-- How to run the lookup where the record's agent runs: argv and process
-- options, or nil when it can't be run there.
function M.resolverCall(rec): ({ string }?, any)
	local def = AGENTS[rec.agent]
	if not def or not def.resolver or rec.host ~= "local" then return nil, nil end
	local stamp = os.date("!%Y%m%d%H%M.%S", (rec.started or os.time()) - 5)
	local argv
	local distro, path = M.wslPath(rec.cwd)
	if distro then
		argv = { "wsl.exe", "-d", distro, "--exec", "/bin/sh", "-s", "--" }
	elseif tern.runtime.os == "windows" then
		return nil, nil -- the script needs sh, which a native Windows shell lacks
	else
		argv = { "/bin/sh", "-s", "--" }
		path = rec.cwd
	end
	local workdir = rec.workdir
	if workdir and workdir ~= "" then
		local first = workdir:sub(1, 1)
		path = if first == "/" or first == "~" or first == "$" then workdir
			else trimPath(path :: string) .. "/" .. workdir
		-- A trailing /. has the script settle the path with cd.
		if first ~= "~" and first ~= "$" then path = trimPath(path :: string) .. "/." end
	end
	table.insert(argv, rec.agent)
	table.insert(argv, path :: string)
	table.insert(argv, stamp)
	for name, value in pairs(rec.dirs or {}) do
		table.insert(argv, name .. "=" .. value)
	end
	return argv, { stdin = M.RESOLVER, timeout_ms = 15000 }
end

export type Found = {
	id: string,
	path: string?,
	at: number?, -- when the process that reports this session started (ms)
	empty: boolean?, -- a live session nothing has been said in
}

function M.parseFound(stdout: string): { Found }
	local found = {}
	for line in stdout:gmatch("[^\r\n]+") do
		local id, path, at = line:match("^([^\t]+)\t([^\t]+)\t?(%d*)$")
		if id then
			local empty = path == "-"
			table.insert(found, { id = id, path = if empty then nil else path,
				at = tonumber(at), empty = empty or nil })
		end
	end
	return found
end

-- How far (ms) a process's own start time may trail the moment its command
-- line was seen, and how far the two clocks may disagree.
local LIVE_AFTER, LIVE_SLACK = 30000, 3000

-- Which of the sessions found is the record's.
--
-- Sessions that running processes report are exact. Among the agents of one
-- CLI running in one folder, a process that reports a session one of them
-- holds is that agent's. The rest, in the order they started, each take the
-- first unassigned process that started when they did. gone says the record's
-- own process has ended (a restart), so no running process is its own.
--
-- Otherwise it is read from the session files (newest first). Sessions other
-- records hold are theirs. Alone in its folder, an agent's session is the
-- newest one (it follows /clear and /resume); beside another agent of the same
-- CLI in that folder it keeps the one it has.
function M.pick(recs, key: string, found: { Found }, gone: boolean?): Found?
	local cur = recs[key]
	if not cur then return nil end
	local live, files = {}, {}
	for _, f in ipairs(found) do
		table.insert(if f.at then live else files, f)
	end

	if #live > 0 and cur.state == "running" and not gone then
		local peers = {}
		for k, r in pairs(recs) do
			if r.agent == cur.agent and r.host == cur.host and r.state == "running"
				and M.samePath(r.cwd, cur.cwd) then
				table.insert(peers, { key = k, id = r.id, started = (r.started or 0) * 1000 })
			end
		end
		table.sort(peers, function(a, b)
			if a.started ~= b.started then return a.started < b.started end
			return a.key < b.key
		end)
		table.sort(live, function(a, b)
			if a.at ~= b.at then return a.at < b.at end
			return a.id < b.id
		end)
		local function fits(f, peer): boolean
			local late = f.at - peer.started
			return late >= -LIVE_SLACK and late <= LIVE_AFTER
		end
		local taken, owned = {}, {}
		for _, peer in ipairs(peers) do
			for i, f in ipairs(live) do
				if peer.id and f.id == peer.id and not taken[i] and fits(f, peer) then
					taken[i], owned[peer.key] = true, f
					break
				end
			end
		end
		if owned[key] then return owned[key] end
		for _, peer in ipairs(peers) do
			if not owned[peer.key] then
				local theirs = nil
				for i, f in ipairs(live) do
					if not taken[i] and fits(f, peer) then
						taken[i], theirs = true, f
						break
					end
				end
				if peer.key == key then
					if theirs then return theirs end
					break
				end
			end
		end
	end

	local claimed, beside = {}, false
	for k, r in pairs(recs) do
		if k ~= key and r.agent == cur.agent and r.host == cur.host then
			if r.id then claimed[r.id] = true end
			if r.state ~= "exited" and M.samePath(r.cwd, cur.cwd) then beside = true end
		end
	end
	local newest, mine = nil, nil
	for _, f in ipairs(files) do
		if f.id == cur.id then mine = f end
		if not newest and not claimed[f.id] then newest = f end
	end
	if mine and beside then return mine end
	return newest or mine
end

-- Stores what a lookup found for the record that asked (the run that started at
-- "started"). Returns true when its session changed.
function M.applyFound(key: string, started: number?, found, gone: boolean?): boolean
	local recs = M.load()
	local cur = recs[key]
	if not cur or cur.started ~= started then return false end
	local chosen = M.pick(recs, key, found, gone)
	local changed = chosen ~= nil
		and (cur.id ~= chosen.id or cur.path ~= chosen.path or cur.empty ~= chosen.empty)
	cur.resolved = os.time()
	if chosen then cur.id, cur.path, cur.empty = chosen.id, chosen.path, chosen.empty end
	M.save(recs)
	return changed
end

return M
