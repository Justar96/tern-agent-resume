-- Window half. It has the palette commands and the status segment, tracks
-- agents on remote hosts, and opens new tabs for agents whose pane did not come
-- back. The host half tracks this machine's panes and types resumes into the
-- shells a restart restores.
local C = require("./common")
local CONFIG = C.CONFIG
local GROUP = "Agent Resume"
local RESOLVE_AFTER_MS = 15000 -- when the host half first looks up a session id
local PROMPT_WAIT_MS = 15000 -- how long a new tab's shell gets to reach its prompt

local function guard(what: string, fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then tern.log.warn("agent-resume: " .. what, err) end
end

-- Status segment --------------------------------------------------------------
--
-- Shows, for the focused pane, the agent that would come back there and its
-- session. A formatter has 4 ms, so it reads a table that events keep current.

local shown: { [string]: { text: string, tone: string, command: string } } = {}
local signature = ""

local function refresh()
	local now, parts = {}, {}
	for k, rec in pairs(C.load()) do
		local text, tone, command = nil, "muted", "plugin.agent-resume.list"
		if rec.state == "running" then
			text = rec.agent .. " " .. C.sessionName(rec)
		elseif rec.state == "interrupted" or rec.state == "exited" then
			text, tone, command = rec.agent .. " stopped", "warn", "plugin.agent-resume.resume"
		end
		if text then
			now[k] = { text = text, tone = tone, command = command }
			table.insert(parts, k .. "=" .. text)
		end
	end
	table.sort(parts)
	local sig = table.concat(parts, "\n")
	shown = now
	if sig ~= signature then
		signature = sig
		pcall(tern.chrome.refresh)
	end
end
C.onChange = refresh

-- The host half writes the records a moment after the window hears the same
-- event, so the window reads them a little later.
local pending: { [number]: boolean } = {}
local function refreshIn(ms: number)
	if pending[ms] then return end
	pending[ms] = true
	tern.timer(ms, function()
		pending[ms] = nil
		guard("refresh", refresh)
	end)
end

tern.chrome.status(function(pane)
	local s = shown[C.key(pane.pane)]
	if not s then return nil end
	return { { text = "↻ " .. s.text, tone = s.tone, command = s.command } }
end)

-- Where a pane is -------------------------------------------------------------

local function tabName(cx, pane: number): string?
	local tab = cx.session:tab_of(pane)
	if not tab then return nil end
	for _, t in ipairs(cx.session:tabs()) do
		if t.id == tab then
			return if t.name and t.name ~= "" then t.name else nil
		end
	end
	return nil
end

local function sessionName(cx): string?
	local ok, s = pcall(function() return cx.sessions:current() end)
	return if ok and s then s.name else nil
end

-- Every pane each attached machine has, and whether the machine is connected.
local function machines(cx)
	local hostOf, connected, count = {}, {}, 0
	for _, h in ipairs(cx.hosts:list()) do
		local name = if h.kind == "local" then "local" else h.name
		connected[name] = h.kind == "local" or h.state == "connected"
		for _, p in ipairs(h.panes or {}) do
			hostOf[C.key(p)] = name
			count += 1
		end
	end
	return hostOf, connected, count
end

-- Tracking --------------------------------------------------------------------
--
-- The host half tracks this machine's panes. The window adds where each pane
-- sits (tab, session) and tracks agents on remote hosts itself.

local function note(cx, pane: number, line: string, started: number?)
	local info = cx.session:pane(pane)
	if not info then return end
	local where = { window = cx:window_key(), tab = tabName(cx, pane), session = sessionName(cx) }
	if C.isLocal(pane) and not started then
		C.update(pane, function(rec)
			if not rec or rec.line ~= line or rec.state ~= "running" then return rec, false end
			if rec.window == where.window and rec.tab == where.tab and rec.session == where.session then
				return rec, false
			end
			rec.window, rec.tab, rec.session = where.window, where.tab, where.session
			return rec
		end)
		return
	end
	local hostOf = machines(cx)
	C.track({ pane = pane, line = line, cwd = info.cwd, host = hostOf[C.key(pane)] or "local",
		started = started, window = where.window, tab = where.tab, session = where.session })
end

-- Agents that were already running when the plugin loaded.
local function adopt(cx)
	local recs = C.load()
	for _, p in ipairs(cx.session:panes()) do
		if p.kind == "terminal" and p.running and not recs[C.key(p.pane)] and C.parse(p.running.line) then
			note(cx, p.pane, p.running.line, os.time() - math.floor((p.running.ms or 0) / 1000))
		end
	end
end

-- Finding what stopped --------------------------------------------------------

-- Every record whose agent is not running and could be started again here:
--   pane     its pane, when that still exists in this window
--   restart  true when a restart ended it, false when it ended by itself
local function stopped(cx)
	local recs = C.load()
	local hostOf, connected, count = machines(cx)
	if count == 0 and #cx.session:panes() > 0 then
		tern.log.warn("agent-resume: the host lists no panes; not guessing what was lost")
		return {}
	end
	local now, changed, found = os.time(), false, {}
	local grace = CONFIG.close_grace_ms / 1000 + 2
	local mine = cx:window_key()
	for k, rec in pairs(recs) do
		local info = if hostOf[k] then cx.session:pane(rec.pane) else nil
		if not connected[rec.host or "local"] then
			-- Its machine is not connected, so the window cannot tell whether it still runs.
		elseif rec.dropping or (rec.closing and now - rec.closing < grace) then
			-- Its pane was closed, and the record is settled shortly.
		elseif rec.state == "resuming" and rec.by ~= mine and now - (rec.claimed or 0) < 60 then
			-- Another window is bringing it back.
		elseif hostOf[k] and not info then
			-- Its pane is in another window.
		elseif info then
			local idle = info.at_prompt and not info.running
			if rec.state == "running" then
				if rec.host ~= "local" and idle and info.last and info.last.line == rec.line then
					-- A remote agent that ended while no window was listening.
					if CONFIG.clean_exit[info.last.status] then
						recs[k] = nil
					else
						rec.state, rec.exit, rec.ended = "exited", info.last.status, now
					end
					changed = true
				end
			elseif rec.state ~= "resuming" then
				table.insert(found, { key = k, rec = rec, pane = rec.pane, restart = rec.state == "interrupted" })
			end
		else
			table.insert(found, { key = k, rec = rec, restart = rec.state ~= "exited" })
		end
	end
	if changed then C.save(recs) end
	table.sort(found, function(a, b) return (a.rec.started or 0) < (b.rec.started or 0) end)
	return found
end

-- Resuming --------------------------------------------------------------------

-- Marks the record as running its resume command in pane, under that pane's key.
local function settle(cx, key: string, pane: number, cmd: string)
	local recs = C.load()
	local rec = recs[key]
	if not rec then return end
	recs[key] = nil
	rec.pane, rec.line, rec.state, rec.started = pane, cmd, "running", os.time()
	rec.resolved, rec.interrupted, rec.exit, rec.ended = nil, nil, nil, nil
	rec.closing, rec.dropping, rec.by, rec.claimed, rec.told = nil, nil, nil, nil, nil
	rec.window = cx:window_key()
	rec.resumed = (rec.resumed or 0) + 1
	recs[C.key(pane)] = rec
	C.save(recs)
end

-- Types the resume command once the new tab's shell waits at its prompt.
local function typeWhenReady(key: string, pane: number, cmd: string, since: number)
	tern.timer(150, function(cx)
		if not cx then return end
		local info = cx.session:pane(pane)
		local rec = C.load()[key]
		if not info or not rec or rec.state ~= "resuming" then return end
		local waited = tern.now() - since
		if info.running then
			-- Another command started there first. The agent stays in the palette.
			C.update(rec.pane, function(r)
				if r then r.state, r.by, r.claimed = "interrupted", nil, nil end
				return r
			end)
			return
		end
		if not info.at_prompt and waited < PROMPT_WAIT_MS then
			typeWhenReady(key, pane, cmd, since)
			return
		end
		if waited < CONFIG.type_delay_ms then
			typeWhenReady(key, pane, cmd, since)
			return
		end
		settle(cx, key, pane, cmd)
		local ok, err = pcall(function() cx:run(pane, cmd .. "\r") end)
		if not ok then cx:toast("error", "Could not resume " .. C.label(rec), tostring(err)) end
	end)
end

local function launch(cx, item): (boolean, string?)
	local rec = C.load()[item.key]
	if not rec then return false, "it is no longer tracked" end
	local cmd = C.resumeLine(rec)
	if not cmd then return false, "its command line could not be rebuilt" end

	if item.pane then
		-- Its pane still exists, so type into the shell that waits in it.
		local info = cx.session:pane(item.pane)
		if not info then return false, "its pane is gone" end
		if info.running or not info.at_prompt then return false, "something is running in its pane" end
		local text = cmd .. "\r"
		if info.cwd ~= "" and not C.samePath(info.cwd, rec.cwd) then
			text = "cd " .. C.quote(C.shellPath(rec.cwd)) .. "\r" .. text
		end
		cx:run(item.pane, text)
		settle(cx, item.key, item.pane, cmd)
		return true, nil
	end

	-- Its pane is gone, so open a tab in its folder, in the session it was in.
	if rec.session then
		local sid = cx.session:find_session(rec.session)
		if sid then pcall(function() cx.sessions:switch(sid) end) end
	end
	local ok, res = pcall(function()
		return cx.hosts:terminal(if rec.host == "local" then "local" else rec.host, { cwd = rec.cwd })
	end)
	if not ok or not res then return false, tostring(res) end
	local pane = res
	local tab = cx.session:tab_of(pane)
	if tab then pcall(function() cx.layout:name_tab(tab, rec.tab or C.label(rec)) end) end

	-- The record moves to the new pane now and stays "resuming" until the command
	-- is typed. That keeps other windows and the host half from starting it too.
	local recs = C.load()
	local moved = recs[item.key]
	if not moved then return false, "it is no longer tracked" end
	recs[item.key] = nil
	moved.pane, moved.state, moved.by, moved.claimed = pane, "resuming", cx:window_key(), os.time()
	moved.closing, moved.dropping = nil, nil
	local key = C.key(pane)
	recs[key] = moved
	C.save(recs)
	typeWhenReady(key, pane, cmd, tern.now())
	return true, nil
end

local function resumeMany(cx, items)
	if #items == 0 then return end
	-- Claim them first, so a second window doesn't start them too.
	local recs, mine, before = C.load(), cx:window_key(), {}
	for _, item in ipairs(items) do
		local r = recs[item.key]
		if r then
			before[item.key] = r.state
			r.state, r.by, r.claimed = "resuming", mine, os.time()
		end
	end
	C.save(recs)

	local session = sessionName(cx)
	local done, failed = {}, {}
	for _, item in ipairs(items) do
		local name = C.label(item.rec)
		local ok, good, why = pcall(launch, cx, item)
		if ok and good then
			table.insert(done, name)
		else
			table.insert(failed, name .. ": " .. tostring(if ok then why else good))
			local recs2 = C.load()
			local r = recs2[item.key]
			if r and r.state == "resuming" then
				r.state, r.by, r.claimed = before[item.key] or "interrupted", nil, nil
				C.save(recs2)
			end
		end
	end
	if session then
		local sid = cx.session:find_session(session)
		if sid then pcall(function() cx.sessions:switch(sid) end) end
	end
	refresh()
	if #done > 0 then
		cx:toast("success", string.format("Resumed %d agent%s", #done, if #done == 1 then "" else "s"),
			table.concat(done, ", "))
	end
	if #failed > 0 then
		cx:toast("error", "Could not resume every agent", table.concat(failed, "; "))
	end
end

-- Agents whose pane did not come back with the window: open them a tab each.
-- The host half has already typed into the panes that did come back.
local function scan(cx)
	local lost = {}
	for _, item in ipairs(stopped(cx)) do
		if item.restart and not item.pane and not item.rec.told then table.insert(lost, item) end
	end
	if #lost == 0 then return end
	if CONFIG.auto_resume then
		resumeMany(cx, lost)
		return
	end
	local recs = C.load()
	for _, item in ipairs(lost) do
		if recs[item.key] then recs[item.key].told = true end
	end
	C.save(recs)
	cx:toast("info", string.format("%d agent%s stopped when Tern restarted", #lost,
		if #lost == 1 then "" else "s"), "Palette › Agent Resume: Resume interrupted agents")
end

-- Palette ---------------------------------------------------------------------

tern.command({ id = "resume", title = "Agent Resume: Resume interrupted agents", group = GROUP,
	icon = "history",
	run = function(cx)
		local found = stopped(cx)
		if #found == 0 then
			cx:toast("info", "No interrupted agents")
			return
		end
		local items = {}
		if #found > 1 then
			table.insert(items, { label = "Resume all", detail = #found .. " agents", all = true })
		end
		for _, item in ipairs(found) do
			local status = C.status(item.rec)
			table.insert(items, {
				label = C.label(item.rec),
				detail = status .. (if item.pane then "" else " · opens a new tab"),
				item = item,
			})
		end
		table.insert(items, { label = "Forget these", detail = "Don't offer them again", forget = true })
		cx:pick({ placeholder = "Resume which agent?", icon = "history", action = "resume", items = items })
			:next(function(choice, err, fresh)
				if not fresh then return end
				if err then
					fresh:toast("error", "Could not show interrupted agents", tostring(err))
					return
				end
				if not choice then return end
				if choice.forget then
					local recs = C.load()
					for _, item in ipairs(found) do recs[item.key] = nil end
					C.save(recs)
					fresh:toast("info", string.format("Forgot %d interrupted agent%s", #found,
						if #found == 1 then "" else "s"))
				elseif choice.all then
					resumeMany(fresh, found)
				else
					resumeMany(fresh, { choice.item })
				end
			end)
	end })

tern.command({ id = "list", title = "Agent Resume: Show tracked agents", group = GROUP,
	icon = "list",
	run = function(cx)
		local rows = {}
		for _, rec in pairs(C.load()) do
			local cmd = C.resumeLine(rec) or rec.line
			table.insert(rows, { label = C.label(rec), detail = C.status(rec) .. " · " .. cmd, copy = cmd,
				at = rec.started or 0 })
			if rec.prev then
				-- The conversation a fresh start of the agent took this pane from.
				local earlier = { agent = rec.agent, line = rec.prev.line, id = rec.prev.id, path = rec.prev.path }
				local old = C.resumeLine(earlier)
				if old then
					table.insert(rows, { label = C.label(rec), detail = "earlier conversation · " .. old,
						copy = old, at = (rec.started or 0) - 1 })
				end
			end
		end
		if #rows == 0 then
			cx:toast("info", "No agents tracked yet", "Start claude, codex, pi or opencode in a terminal pane")
			return
		end
		table.sort(rows, function(a, b) return a.at > b.at end)
		cx:pick({ placeholder = "Tracked agents (↵ copies the resume command)", icon = "list",
			action = "copy", items = rows })
			:next(function(choice, _err, fresh)
				if fresh and choice then
					fresh:copy(choice.copy)
					fresh:toast("info", "Copied", choice.copy)
				end
			end)
	end })

tern.command({ id = "forget", title = "Agent Resume: Forget all tracked agents", group = GROUP,
	icon = "trash",
	run = function(cx)
		C.save({})
		cx:toast("info", "Agent Resume forgot every tracked agent")
	end })

-- Events ----------------------------------------------------------------------

tern.on("command_started", function(ev, cx)
	if not C.parse(ev.line) then return end
	if C.isLocal(ev.pane) then
		-- Once the host half has written the record, add where the pane sits.
		local pane, line = ev.pane, ev.line
		tern.timer(500, function(fresh)
			if fresh then guard("note", note, fresh, pane, line) end
			guard("refresh", refresh)
		end)
		refreshIn(RESOLVE_AFTER_MS + 3000)
	else
		guard("track", note, cx, ev.pane, ev.line, os.time())
	end
end)

tern.on("command_finished", function(ev, _cx)
	if not shown[C.key(ev.pane)] then return end
	if C.isLocal(ev.pane) then
		refreshIn(500)
	else
		guard("finish", C.finished, ev.pane, ev.status, ev.line)
	end
end)

tern.on("pane_closed", function(ev, _cx)
	guard("close", function()
		if C.load()[C.key(ev.pane)] then C.closed(ev.pane, true) end
	end)
end)

tern.on("window_start", function(cx)
	-- The first window looks first. The others wait 3 s more, so it can claim what it resumes.
	local delay = CONFIG.restore_delay_ms + (if cx:window_key() == "" then 0 else 3000)
	tern.timer(delay, function(fresh)
		if not fresh then return end
		guard("scan", scan, fresh)
		guard("adopt", adopt, fresh)
		guard("refresh", refresh)
	end)
end)

guard("refresh", refresh)
