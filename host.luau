-- Host half. It runs in the session daemon, where the panes run, so it hears
-- every agent start, finish and pane exit on this machine whether or not a
-- window is open. It looks up session ids, types the resume command into each
-- shell a restarted daemon restores, and offers the Agents widget.
local C = require("./common")
local CONFIG, AGENTS = C.CONFIG, C.AGENTS

local LOADED = tern.now()
local RESOLVE_AFTER_MS = 15000 -- most CLIs write their session file with the first message
local RESOLVE_WAIT_MS = 6000 -- how long a restore waits for a last lookup
local RESTORE_WINDOW_MS = 120000 -- panes the daemon starts this soon after it loaded are restores
local SETTLE_MS = 25000 -- restored panes have reported in by then
local TICK_MS = 60000
local PALETTE = "Palette › Agent Resume: Resume interrupted agents"

local function guard(what: string, fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then tern.log.warn("agent-resume: " .. what, err) end
end

-- Subscribes to an event that older Terns lack. There the registration fails
-- and the rest of the plugin still loads.
local function onNewer(name: string, fn)
	local ok, err = pcall(function() (tern.on :: any)(name, fn) end)
	if not ok then tern.log.info("agent-resume: this Tern has no " .. name .. " event", err) end
end

local function paneInfo(pane: number)
	for _, p in ipairs(tern.pane.list()) do
		if p.pane == pane then return p end
	end
	return nil
end

-- Session ids -----------------------------------------------------------------

-- One lookup process at a time, each record at most once in the queue.
local queue: { { key: string, done: ((boolean) -> ())?, gone: boolean? } } = {}
local active = false

local function pump()
	while not active do
		local job = table.remove(queue, 1)
		if not job then return end
		local rec = C.load()[job.key]
		local argv, opts = nil, nil
		if rec then argv, opts = C.resolverCall(rec) end
		local started = rec and rec.started
		local function finish(ok: boolean)
			if job.done then guard("lookup", job.done, ok) end
		end
		if not argv then
			finish(false)
		else
			local ok, err = pcall(tern.process.run, argv, opts, function(result)
				active = false
				guard("lookup", function()
					if result.status == 0 then
						C.applyFound(job.key, started, C.parseFound(result.stdout), job.gone)
					else
						tern.log.debug("agent-resume: lookup", rec.agent, result.status, result.stderr)
					end
				end)
				finish(result.status == 0)
				pump()
			end)
			if ok then
				active = true
			else
				tern.log.warn("agent-resume: could not start the session lookup", err)
				finish(false)
			end
		end
	end
end

-- gone: the record's process has ended, so no running process is its own.
local function resolve(key: string, done: ((boolean) -> ())?, gone: boolean?)
	if not done then
		for _, job in ipairs(queue) do
			if job.key == key and not job.done then return end
		end
	end
	table.insert(queue, { key = key, done = done, gone = gone })
	pump()
end

local function resolveLater(key: string, agent: string)
	local def = AGENTS[agent]
	if def and def.resolver then
		tern.timer(RESOLVE_AFTER_MS, function() guard("lookup", resolve, key) end)
	end
end

-- Typing a resume -------------------------------------------------------------

-- Types the record's resume command into its pane, which must hold a shell
-- waiting at its prompt. Returns whether it typed, and the reason when it didn't.
local function typeResume(key: string): (boolean, string?)
	local rec = C.load()[key]
	if not rec then return false, "it is no longer tracked" end
	local info = paneInfo(rec.pane)
	if not info then return false, "its pane is gone (" .. PALETTE .. " opens it a tab)" end
	if info.busy then return false, "something is running in its pane" end
	local cmd = nil
	C.update(rec.pane, function(cur)
		if not cur or cur.state == "resuming" then return cur, false end
		cmd = C.resumeLine(cur)
		if not cmd then return cur, false end
		cur.state, cur.line, cur.started = "running", cmd, os.time()
		cur.resolved, cur.interrupted, cur.exit, cur.ended, cur.told = nil, nil, nil, nil, nil
		cur.resumed = (cur.resumed or 0) + 1
		return cur
	end)
	if not cmd then return false, "its command line could not be rebuilt" end
	local text = cmd .. "\r"
	if info.cwd and info.cwd ~= "" and not C.samePath(info.cwd, rec.cwd) then
		-- The shell is in another folder now, and the agent finds its session from its own.
		text = "cd " .. C.quote(C.shellPath(rec.cwd)) .. "\r" .. text
	end
	tern.pane.write(rec.pane, text)
	resolveLater(key, rec.agent)
	return true, nil
end

-- Bringing agents back after a restart ----------------------------------------
--
-- A restarted daemon restores each pane under the id it had, as a new login
-- shell. The spawn filter names the pane, and the shell's first prompt reports
-- its directory (cwd). Tern itself reopens omp and ACP chats (reopen) and may
-- run an agent's command line again. Whatever starts in the pane first keeps it.
--
-- Only agents that were running when the daemon went down are typed back. An
-- agent that is not typed back (auto_resume is off, its pane was busy) becomes
-- "interrupted" and waits for the widget or the palette, through later
-- restarts too.

local restoring: { [string]: any } = {}
local native: { [string]: boolean } = {}
local waiting: { count: number, cx: any }? = nil

local function markInterrupted(pane: number)
	C.update(pane, function(rec)
		if not rec or rec.state ~= "running" then return rec, false end
		rec.state, rec.interrupted = "interrupted", os.time()
		return rec
	end)
end

local function cancelRestore(key: string)
	local r = restoring[key]
	if not r then return end
	restoring[key] = nil
	markInterrupted(r.pane)
end

local function step(key: string)
	local r = restoring[key]
	if not r then return end
	if native[key] then
		cancelRestore(key)
		return
	end
	local now = tern.now()
	if not r.ready and now - r.since >= CONFIG.prompt_wait_ms then
		r.ready = now - CONFIG.prompt_settle_ms
	end
	if r.ready and now - r.ready >= CONFIG.prompt_settle_ms
		and (not r.resolving or now - r.since >= RESOLVE_WAIT_MS) then
		restoring[key] = nil
		local ok, why = typeResume(key)
		if not ok then
			tern.log.info("agent-resume: " .. r.agent .. " was not brought back: " .. tostring(why))
			markInterrupted(r.pane)
		end
		return
	end
	tern.timer(200, function() guard("restore", step, key) end)
end

local function beginRestore(pane: number, cwd: string?)
	local key = C.key(pane)
	local auto, agent = false, nil
	C.update(pane, function(rec)
		if not rec or rec.host ~= "local" then return rec, false end
		local dirty = rec.closing ~= nil or rec.dropping ~= nil
		rec.closing, rec.dropping = nil, nil -- the pane is back: it was not closed
		if rec.state ~= "running" then return rec, dirty end
		agent = rec.agent
		local def = AGENTS[rec.agent]
		auto = CONFIG.auto_resume and def ~= nil and not def.native and not native[key]
			and tern.now() - LOADED < RESTORE_WINDOW_MS
			and C.samePath(rec.cwd, cwd) and C.resumeLine(rec) ~= nil
		if auto then return rec, dirty end
		rec.state, rec.interrupted = "interrupted", os.time()
		return rec
	end)
	if not agent then return end
	if not auto then
		restoring[key] = nil
		return
	end
	local r = { pane = pane, agent = agent, since = tern.now(), resolving = AGENTS[agent].resolver }
	restoring[key] = r
	if r.resolving then
		-- The agent is gone, so what its folder holds now is its last session.
		resolve(key, function() r.resolving = false end, true)
	end
	step(key)
end

tern.on("spawn", function(spec)
	-- The pane waits on this filter, so it only notes the pane. The work happens
	-- in a timer, and the spec is left as it is.
	pcall(function()
		local pane = tonumber(spec.env and spec.env.TERN_PANE)
		if not pane or not C.load()[C.key(pane)] then return end
		local cwd = spec.cwd
		tern.timer(0, function() guard("restore", beginRestore, pane, cwd) end)
	end)
	return nil
end)

onNewer("reopen", function(ev)
	-- Tern opens this pane's chat again itself, so the plugin leaves the pane alone.
	pcall(function()
		if ev.how == "fork" then return end
		local pane = ev.pane
		local key = C.key(pane)
		native[key] = true
		tern.timer(0, function()
			restoring[key] = nil
			guard("reopen", C.update, pane, function(_rec) return nil end)
		end)
	end)
	return nil
end)

-- One toast for all the agents a restart left waiting.
local function announce(cx)
	if waiting then
		waiting.count += 1
		return
	end
	local w = { count = 1, cx = cx }
	waiting = w
	tern.timer(1500, function()
		waiting = nil
		guard("toast", function()
			w.cx:toast("info", string.format("%d agent%s stopped when Tern restarted", w.count,
				if w.count == 1 then "" else "s"), PALETTE)
		end)
	end)
end

tern.on("cwd", function(ev, cx)
	guard("cwd", function()
		local key = C.key(ev.pane)
		local r = restoring[key]
		if r then
			if not r.ready then r.ready = tern.now() end
			return
		end
		-- The first prompt of a restored shell whose agent is left to the user.
		if tern.now() - LOADED > RESTORE_WINDOW_MS or native[key] then return end
		local told = false
		C.update(ev.pane, function(rec)
			if not rec or rec.state ~= "interrupted" or rec.told then return rec, false end
			rec.told, told = true, true
			return rec
		end)
		if told then announce(cx) end
	end)
end)

-- Tracking --------------------------------------------------------------------

tern.on("command_started", function(ev, cx)
	guard("track", function()
		local key = C.key(ev.pane)
		cancelRestore(key) -- a command runs there now, and typing would go to it
		native[key] = nil
		local rec, note = C.track({ pane = ev.pane, line = ev.line, cwd = ev.cwd, host = "local" })
		if not rec then return end
		if note == "fresh" then
			cx:toast("info", rec.agent .. " started a new conversation here",
				"Its earlier one is under Palette › Agent Resume: Show tracked agents")
		end
		resolveLater(key, rec.agent)
	end)
end)

tern.on("command_finished", function(ev, _cx)
	guard("finish", function()
		if C.finished(ev.pane, ev.status, ev.line) == "exited" then
			resolve(C.key(ev.pane)) -- it crashed: look up its last session now
		end
	end)
end)

tern.on("pane_exited", function(ev, _cx)
	guard("exit", function()
		local key = C.key(ev.pane)
		restoring[key], native[key] = nil, nil
		-- A shell that ended with 0 was left on purpose (exit, ⌃D).
		C.closed(ev.pane, ev.status == 0)
	end)
end)

-- Widget ----------------------------------------------------------------------
--
-- "Agents" in the widget bar shows how many agents are tracked. Its card has a
-- row for each, with buttons to resume it, copy its resume command or forget it.

local view: any = nil

local function clip(s: string, n: number): string
	if #s <= n then return s end
	-- Cut before the character the limit falls in, so the text stays valid UTF-8.
	return (s:sub(1, n):gsub("[\192-\255]?[\128-\191]*$", "")) .. "…"
end

local RANK = { interrupted = 1, exited = 2, resuming = 3, running = 4 }

local function rebuild()
	local list = {}
	for k, rec in pairs(C.load()) do table.insert(list, { key = k, rec = rec }) end
	if #list == 0 then
		view = nil
		return
	end
	table.sort(list, function(a, b)
		local ra, rb = RANK[a.rec.state] or 9, RANK[b.rec.state] or 9
		if ra ~= rb then return ra < rb end
		local sa, sb = a.rec.started or 0, b.rec.started or 0
		if sa ~= sb then return sa > sb end
		return a.key < b.key
	end)
	local rows, stopped = {}, 0
	for _, item in ipairs(list) do
		local rec = item.rec
		local idle = rec.state == "interrupted" or rec.state == "exited"
		if idle then stopped += 1 end
		if #rows < 32 then
			local text, tone = C.status(rec)
			local actions = {}
			if idle and rec.host == "local" then table.insert(actions, { id = "resume", label = "Resume" }) end
			table.insert(actions, { id = "copy", label = "Copy" })
			if idle then table.insert(actions, { id = "forget", label = "Forget" }) end
			table.insert(rows, { id = item.key, label = clip(C.label(rec), 120), text = clip(text, 160),
				tone = tone, actions = actions })
		end
	end
	local text = string.format("%d agent%s", #list, if #list == 1 then "" else "s")
	if stopped > 0 then text ..= string.format(" · %d stopped", stopped) end
	view = { text = text, tone = if stopped > 0 then "warn" else nil, card = rows }
end

local chrome = tern.chrome
local function redraw()
	guard("widget", rebuild)
	if chrome and chrome.refresh then pcall(chrome.refresh) end
end

guard("widget", rebuild)
if chrome and chrome.widget then
	guard("widget", chrome.widget, "agents", {
		name = "Agents",
		description = "Agent CLIs that come back in their sessions after a restart",
		icon = "history",
		render = function(_pane)
			return view
		end,
	})
	C.onChange = redraw
end

onNewer("widget_action", function(ev, cx)
	guard("widget", function()
		if ev.widget ~= "agents" then return end
		local rec = C.load()[ev.row]
		if not rec then
			redraw()
			return
		end
		if ev.act == "copy" then
			local cmd = C.resumeLine(rec) or rec.line
			cx:copy(cmd)
			cx:toast("info", "Copied the resume command", cmd)
		elseif ev.act == "forget" then
			local recs = C.load()
			recs[ev.row] = nil
			C.save(recs)
		elseif ev.act == "resume" then
			local ok, why = false, "it runs on another machine: use " .. PALETTE
			if rec.host == "local" then
				restoring[ev.row] = nil
				ok, why = typeResume(ev.row)
			end
			if not ok then cx:toast("error", "Could not resume " .. C.label(rec), why) end
		end
	end)
end)

-- Housekeeping ----------------------------------------------------------------

-- Compares the records with the panes that exist. It drops old records, notices
-- agents that ended or lost their pane while nothing was listening, and looks
-- up session ids again.
local function reconcile()
	local now = os.time()
	local settled = tern.now() - LOADED >= SETTLE_MS
	local grace = CONFIG.close_grace_ms / 1000 + 2
	local listed = {}
	for _, p in ipairs(tern.pane.list()) do listed[C.key(p.pane)] = p end
	local recs, changed = C.load(), false
	for k, rec in pairs(recs) do
		local pane = listed[k]
		if now - (rec.started or 0) > CONFIG.max_age_days * 86400 then
			recs[k] = nil
			changed = true
		elseif rec.state == "resuming" then
			-- A window that never finished opening its tab.
			if now - (rec.claimed or 0) > 120 then
				rec.state, rec.by, rec.claimed = "interrupted", nil, nil
				changed = true
			end
		elseif rec.host ~= "local" or restoring[k] then
			-- Windows keep the records of remote hosts, and a restore is still under way.
		elseif pane then
			if rec.state == "running" and not pane.busy and now - (rec.started or 0) > 30 then
				-- It ended while nothing was listening.
				rec.state, rec.ended = "exited", now
				changed = true
			end
		elseif settled then
			if rec.closing then
				if now - rec.closing > grace then
					recs[k] = C.settleClosed(rec)
					changed = true
				end
			elseif rec.state == "running" then
				-- Its pane did not come back; a window opens it a tab.
				rec.state, rec.interrupted = "interrupted", now
				changed = true
			end
		end
	end
	if changed then C.save(recs) end
	for k, rec in pairs(recs) do
		local def = AGENTS[rec.agent]
		if rec.host == "local" and rec.state == "running" and listed[k] and def and def.resolver then
			local every = if rec.empty then 45 elseif rec.id then 180 else 120
			if not rec.resolved or now - rec.resolved >= every then resolve(k) end
		end
	end
	redraw() -- shows what windows wrote since the last tick
end

local function tick()
	guard("reconcile", reconcile)
	tern.timer(TICK_MS, tick)
end
tern.timer(SETTLE_MS, tick)
