-- Host half: runs in the session daemon, so it hears agents finish and panes
-- exit even while no window is open.
local C = require("./common")

-- On Windows, note which shell an agent's pane was launched with: here the pane
-- list names the pane's own program (pwsh.exe, bash.exe), where the window sees
-- the agent running in the foreground.
tern.on("command_started", function(ev, _cx)
	if tern.runtime.os ~= "windows" or not C.maybeAgent(ev.line) then return end
	local panes, shell = {}, nil
	for _, p in ipairs(tern.pane.list()) do
		panes[C.key(p.pane)] = true
		if p.pane == ev.pane then shell = C.shellFor(p.cwd, "local", p.program) end
	end
	if not shell then return end
	-- Drop panes that went without a pane_exited.
	local map = C.paneShells()
	for k in pairs(map) do
		if not panes[k] then map[k] = nil end
	end
	map[C.key(ev.pane)] = shell
	pcall(tern.kv.set, C.SHELLS_KV, map)
	C.update(ev.pane, function(rec)
		if rec and rec.host == "local" then rec.shell = shell end
		return rec
	end)
end)

tern.on("command_finished", function(ev, _cx)
	C.finished(ev.pane, ev.status, ev.line)
end)

tern.on("pane_exited", function(ev, _cx)
	C.closed(ev.pane)
	C.setPaneShell(ev.pane, nil)
end)
