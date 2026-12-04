-- Host half: runs in the session daemon, so it hears agents finish and panes
-- exit even while no window is open.
local C = require("./common")

tern.on("command_finished", function(ev, _cx)
	C.finished(ev.pane, ev.status, ev.line)
end)

tern.on("pane_exited", function(ev, _cx)
	C.closed(ev.pane)
end)

-- The flags that open a record's session again, for the agents a shell wrapper
-- can add them to. Claude and pi only with a known session; opencode's ids
-- aren't looked up, so it continues the folder's latest.
local RESUME_ARGS = {
	claude = function(rec) return if rec.id then { "--resume", rec.id } else nil end,
	pi = function(rec)
		local ref = rec.path or rec.id
		return if ref then { "--session", ref } else nil
	end,
	opencode = function(_rec) return { "--continue" } end,
}

-- After a daemon restart Tern starts a pane again under its old id and, when it
-- was running an agent CLI, types that command line at its first prompt: the
-- same line, so a new conversation. A shell wrapper (see the README) can't tell
-- which session that pane had; the restored pane gets it here as
-- AR_RESUME_AGENT and AR_RESUME_ARGS (one argument per line). New panes have
-- new ids and get nothing.
tern.on("spawn", function(spec)
	local pane = tonumber(spec.env.TERN_PANE or "")
	if not pane then return nil end
	local rec = C.load()[C.key(pane)]
	if not rec or rec.state ~= "running" or (rec.host or "local") ~= "local" then return nil end
	local build = RESUME_ARGS[rec.agent]
	local args = build and build(rec)
	if not args then return nil end
	spec.env.AR_RESUME_AGENT = rec.agent
	spec.env.AR_RESUME_ARGS = table.concat(args, "\n")
	return spec
end)
