# tern-agent-resume

Herdr-style agent resume for Tern. If Tern's daemon or the whole machine
restarts while Claude Code, Codex, pi or opencode is running in a pane, the
agent comes back in its own conversation, in the same pane and folder, with
the flags you started it with.

```sh
tern plugin install github.com/Justar96/tern-agent-resume
# or, to edit a local checkout in place
tern plugin link <path-to-checkout>
tern plugin list        # should show: agent-resume … ready
```

From a checkout inside WSL, install a copy with
`tern plugin install '\\wsl.localhost\<distro>\<path>' --force` and run it
again after each edit.

## What happens after a restart

A restarted daemon restores every pane under the id it had, as a new login
shell in the folder it was in. The plugin's host half runs inside the daemon.
For each restored pane whose agent was running when the daemon went down, it
looks up the agent's last session once more, waits for the shell's first
prompt, and types the resume command there. No window has to be open.

It types nothing when another command starts in the pane first, when the
shell came back in a different folder, or when `auto_resume` is off.
The agent is then marked as interrupted. A toast says how many agents are
waiting, and the widget and the palette offer them until you resume or forget
them. A later restart leaves an interrupted agent alone.

Tern reopens omp and `tern acp` chats itself, so the plugin leaves those
panes to Tern.

If a pane did not come back at all, the window half opens a tab for its agent
4 s after the window starts, in the same folder and session and under the same
tab name, and types the resume command once the new shell reaches its prompt.

A window that crashes or closes needs none of this, because the daemon keeps
the agents running.

## How it tracks agents

1. Tern's shell integration reports every command line a pane runs
   (`command_started`). When the line starts an interactive agent session,
   the plugin stores a record with the pane, folder, command line and start
   time. One-shot runs such as `claude -p` or `codex exec` are ignored.
2. About 15 s later, and every few minutes after that, it looks up the
   session the agent is in. The lookup is a small shell script that runs where
   the agent runs. On Windows it goes through `wsl.exe -d <distro>` when the
   pane's folder is `\\wsl.localhost\…`.
   - Claude Code: `~/.claude/sessions/<pid>.json`, which every running
     Claude Code writes with its session id and start time, then
     `~/.claude/projects/<cwd with non-alphanumerics as ->/<id>.jsonl`
   - Codex: `~/.codex/sessions/**/rollout-*-<id>.jsonl`, matched on `"cwd"`
   - pi: `~/.pi/agent/sessions/--<cwd with / as ->--/<time>_<id>.jsonl`

   Inline `CLAUDE_CONFIG_DIR=`, `CODEX_HOME=`, `PI_CODING_AGENT_DIR=` and
   `PI_CODING_AGENT_SESSION_DIR=`, pi's `--session-dir` and `--agent-dir`,
   and Codex's `-C` move the lookup with them. The folder is tried under the
   path the shell reports and under the path behind its symlinks.
3. When the agent exits with 0 or 130 (Ctrl-C) the record is dropped. Any other
   status keeps it as `exited`. An exited agent is offered in the widget and
   the palette, and only you resume it.
4. When its pane goes away, the record is settled 10 s later. A shell that
   exited with 0 and a pane you closed are forgotten. A pane that died keeps
   its record. The delay is there for shutdowns: if Tern goes down with the
   machine inside those 10 s, the record survives.

Because Claude Code reports its session per process, two Claude agents in one
folder each keep their own conversation, and a `/clear` is followed within a
few minutes. A Claude session in which nothing was said yet is started
again with your flags, since there is no conversation to resume.

## Resume commands

| Agent    | With a known session                     | Without            |
|----------|------------------------------------------|--------------------|
| claude   | `claude <your flags> --resume <id>`      | `--continue`       |
| codex    | `codex resume <your flags> <id>`         | `resume --last`    |
| pi       | `pi <your flags> --session <file>`       | `--continue`       |
| omp      | `omp <your flags> --resume=<id>`         | `--continue`       |
| opencode | `opencode <your flags> --session <id>`   | `--continue`       |
| copilot  | `copilot <your flags> --resume=<id>`     | `--continue`       |
| gemini   | `gemini <your flags> --resume <id>`      | `--resume latest`  |

Unlike herdr (see herdr discussion #1080), your original flags and inline env
are kept, for example `CLAUDE_CONFIG_DIR=… claude --dangerously-skip-permissions`.
The initial prompt, Codex's `-i` images and any old `--resume` or
`--continue` are dropped. omp is tracked and offered, and never typed for you.

The flag tables were checked against Claude Code 2.1, Codex CLI 0.173, pi 1.8,
omp 19 and opencode 2.

## Widget, status segment and palette

Add the Agents widget from the palette with Edit widgets…. It shows how many
agents are tracked and how many are stopped. Its card has a row for each
agent with its state and session, and buttons:

- Resume types the resume command into the agent's pane. If the shell has
  moved to another folder it runs `cd` first.
- Copy puts the resume command on the clipboard.
- Forget drops the record.

The Plugin segments widget shows `↻ claude 45476fb4` for the focused pane
when an agent is tracked there, or `↻ claude stopped`.

The palette has three commands:

- Agent Resume: Resume interrupted agents. Pick one, Resume all, or Forget
  these. Agents that crashed are listed too. An agent whose pane is gone gets
  a new tab.
- Agent Resume: Show tracked agents. It lists each agent's state, session and
  resume command, and ↵ copies the command. If you started an agent fresh in
  a pane that held an interrupted conversation, the earlier conversation is
  listed too.
- Agent Resume: Forget all tracked agents.

## Settings

These are at the top of `common.luau`:

- `auto_resume = true`: resume after a restart, like herdr's
  `resume_agents_on_restore`. Set it to `false` to only get a toast.
- `aliases = { cc = "claude" }`: other names you launch agents by.
- `clean_exit`: the exit statuses that forget an agent.
- `prompt_settle_ms`, `prompt_wait_ms`: how long a restored shell's first
  prompt stands before the command is typed, and how long to wait for that
  prompt.
- `restore_delay_ms`, `type_delay_ms`: the same for tabs the window half
  opens.
- `close_grace_ms`, `max_age_days`.

## Limits

- It needs Tern's shell integration to see command lines. That works in WSL
  bash, where Tern sets it up through `TERN_WSL_INTEGRATION`. Agents started
  as Tern's native agent blocks (omp via Carly or Overseer) aren't covered.
- Codex and pi sessions come from the files on disk. If two agents of the same
  CLI start in the same folder within a few seconds, they can swap sessions,
  and beside another agent in its folder a `/resume` to another conversation
  isn't noticed. Two Claude agents started in the same second in one folder
  can swap too.
- `~/.claude/sessions` is not a documented interface. If Claude Code stops
  writing it, the plugin falls back to the session files.
- opencode, omp, copilot and gemini always use their "continue latest in this
  folder" form. So does an agent in a native Windows shell, where the lookup
  script cannot run.
- A config directory set with `export` in the shell, or hidden in an alias, is
  invisible to the lookup. Put it inline on the command line, or expect the
  continue form.
- Agents on remote hosts are tracked by the window, their session ids aren't
  looked up, and they are resumed from the palette while the host is
  connected.
- The restart behaviour was verified on Tern 0.9.43 on Windows with WSL
  shells. If a Tern restores panes under new ids, the window half's new tabs
  take over.

## Development

`tern plugin types .` writes `tern.d.luau` for luau-lsp:

```sh
luau-lsp analyze --platform=standard --definitions=@tern=tern.d.luau host.luau window.luau
```

To try a change without touching your own sessions, run a second daemon with
its own config and socket, and drive its panes with `tern run` and
`tern capture`:

```sh
export TERN_CONFIG_DIR=/tmp/tern-test TERN_DAEMON_SOCKET=/tmp/tern-test/daemon.sock
tern daemon &
tern plugin install . --force
```

On Windows the socket is a named pipe such as `\\.\pipe\tern-test`. Set both
variables: with only `TERN_CONFIG_DIR`, `tern` commands reach your real
daemon.
