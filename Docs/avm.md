# avm and agent-vm connect

`avm` runs an agent (Claude Code, Codex, opencode), a login shell or a command in an agent-vm box, on your terminal, with the current folder shared into the box at the same path. A folder shared read-write is snapshotted first, and afterwards avm reports what changed and lets you keep the changes or undo them. `avm` is a symlink to `agent-vm`: started under that name, agent-vm is `agent-vm connect`, and every form below works with either name (`avm dev1` is `agent-vm connect dev1`).

## Forms

```
avm [to] [<box>] [--box <box>] [--agent <id> | --shell | -- <command> ...] [--project <folder> | --no-project]
    [--read-only] [--no-snapshot | --git-snapshot | --whole-snapshot] [--stop | --no-stop] [--no-clipboard]
    [--secret NAME ...] [--env NAME[=VALUE] ...] [--dry-run]
avm new <image> [--temp | --name <box>] [--refresh] [--allow RULE ...] [--cpus N] [--memory-gb N]
    [the same --agent, --shell, -- <command>, sharing and --dry-run options]
avm list [--json] [--project <folder>]
avm agents [--json]
```

- **`avm`** shows the list of boxes; **`avm <box>`** takes that box; **`avm new <image>`** makes a new box from the image (see [New boxes](#new-boxes)).
- **`to`** is the default subcommand, so `avm dev1` is `avm to dev1`. A box named `new`, `list`, `agents`, `to` or `help` is reached with `--box`: `avm --box list`.
- **What runs:** an agent from the catalog (`--agent <id>`; see [Agents](#agents)), the account's login shell (`--shell`), or the command after `--`; without any of them, avm shows the list of what it can run. An agent or a command runs through the login shell as well (`$SHELL -l -c`), so `~/.zprofile` applies as it does in `agent-vm box shell`, with its words passed unchanged.
- **`--project <folder>`** shares that folder instead of the current one; **`--no-project`** shares none, and the program starts in the box user's home folder.
- **`--read-only`** shares the folder read only: programs in the box cannot change it, so no snapshot is taken. **`--no-snapshot`** shares it read-write without a snapshot, so there is nothing to report or undo afterwards. **`--git-snapshot`** snapshots only the folder's git folders, for a huge folder; see [A snapshot of the git folders only](#a-snapshot-of-the-git-folders-only). What was snapshotted is remembered for the folder and used the next time without any of these options (since 0.7.36); **`--whole-snapshot`** goes back to the whole folder. See [What is snapshotted, per folder](#what-is-snapshotted-per-folder).
- **`--secret`** and **`--env`** are passed on to `agent-vm exec` (see the README's Boxes and exec section): `--secret NAME` takes a value from your Keychain, `--env NAME=VALUE` or `--env NAME` sets a variable.
- **`--stop`** stops a kept box after the session and **`--no-stop`** leaves it running, without the question avm asks otherwise (since 0.7.42); see [Stopping the box](#stopping-the-box). Neither matters for a temporary box, which is always stopped and deleted.
- **`--no-clipboard`**: text the program copies is not put on your Mac's clipboard (see [Terminals](#terminals)).
- **`--dry-run`** prints the steps instead of taking them, and exits 0. It creates, starts, shares, stores and remembers nothing, asks nothing, and needs a terminal only to show a list.
- **`avm --version`** and **`avm help <subcommand>`** work as for agent-vm. `avm --help` lists the subcommands; the options are under `avm to --help`.

## What happens

1. **The folder:** `--project`, or the current folder. It must be a folder you can share: not the disk's root, your home folder or a folder containing it, anything inside `~/Library` or a hidden folder of your home, the agent-vm store, `/dev` or `/cores`, a folder of programs the Mac runs (`/usr`, `/opt`, `/Library`, `~/bin`, ...), a temporary folder itself (`/private/tmp`) or the folder the running agent-vm is in, unless shared with `--read-only`, or a path through a link inside a project, which a box may have made (the current folder is taken as the shell names it, `$PWD`). When the current folder cannot be shared, avm on a terminal asks whether to connect without a folder. A folder named with `--project` that cannot be shared is an error.
2. **The box:** the one named, the one you choose in the list (below), or a new one from an image. Disposable boxes that have stopped are deleted first, as `box list` does (`box gc`).
3. **What to run:** the one named, or the one you choose in the second list: the agents, then the login shell. For a running box, avm first checks which agents it has, and one it lacks cannot be chosen.
4. **Questions, for an agent:** when none of its secrets is set, avm offers to set one; when the box does not allow its hosts, avm asks to add them. See [Agents](#agents).
5. **Create and start:** a new box is created first (`Creating box avm-dev-agents-3f2a91 from dev-agents (temporary: deleted when you leave)`), and the next line says what it may reach (`it allows: pack:anthropic`, since 0.5.13): a new box takes the agent's hosts and your `--allow` rules without a question, so they are always shown. A stopped box is started (`Starting box dev1`, then `Box dev1 is running (14 s)`). A box that is stopping is waited for, then started again. avm makes itself the owner of a temporary box it created only: that box stops when avm exits, however it exits. Any other box has no owner: it runs on after avm exits, unless you have it stopped after the session. While it starts, the line shows the seconds passing and how long the box took the last time (`Starting box dev1  12 s (usually about 29 s)`); without cursor control (`TERM=dumb`), a line every 10 seconds.
6. **Installed?** For an agent not checked in the list (named with `--agent`, or a box that was stopped), avm checks that its command is in the box. When it is not, avm says how to get it and stops (or, when you chose the agent in the list, shows the list again).
7. **Share:** the folder is shared into the box at the same path (`Sharing ~/src/app (read-write)`). A Linux box shares up to 8 folders at once, a macOS box one at a time. When the folder cannot be shared now (programs in a macOS box still use another folder; in a Linux box, programs use a folder around or inside it, or all 8), the box refuses: avm says so and, when you chose the box in the list, shows the list again. When the box already shares another folder, avm says that the sessions in it are not kept apart (`Note: box dev1 also shares ~/src/lib; ...`): every program in the box can read all its folders and change those shared for writing, and what one session changes in another's folder shows in that session's report and is taken back by its undo. A box of its own keeps a project apart ([README](../README.md#several-projects-in-one-linux-box)).
8. **Snapshot:** a folder shared read-write is snapshotted (`Snapshot of ~/src/app taken (session 20260926-101500-7c1e)`), unless `--no-snapshot`; see [Snapshot and report](#snapshot-and-report).
9. **Remember:** the choices are recorded for the folder (below).
10. **The session:** `agent-vm exec --tty` runs as avm's child on your terminal. Your terminal is in raw mode, so keys such as Control-C go to the program, and the window size follows. Exit the agent or the shell (or let the command end) to come back.
11. **After:** the terminal's settings are put back, the cursor is shown and text attributes are reset, even if the session was killed. When it did not end normally, mouse reporting, bracketed paste and the kitty keyboard mode are turned off too. After an agent or the shell the window is then cleared (since 0.7.47): what is on it moves up into the terminal's history, where you can scroll back to it (rows under the cursor, empty as a rule, are erased), and avm goes on from the top of an empty window, so its question and the report are not lost among what the session left (an agent with a full-screen interface gives the window back as it was before the session, lines from before avm included). An agent that ended with an error is named with its status (`Claude Code ended with status 1; what it printed last is in the terminal's history, above this window`). A command's output stays where it is (`avm dev1 -- make`). It is `exec --tty --clear-after`, which avm passes.
12. **Stop the box?** A temporary box is stopped and deleted right after the session, before the report (`Stopping box avm-dev-agents-3f2a91 (temporary)`, then `stopped and deleted (5 s)`), so nothing in it can change the folder during an undo. For a kept box avm asks, at the same point and for the same reason (`Stop box dev1? [y/N]`; see [Stopping the box](#stopping-the-box)).
13. **The report**, when a snapshot was taken: what changed, then keep or undo (below).
14. A kept box that was not stopped: `Box dev1 keeps running; stop it with: agent-vm box stop dev1`.

avm deletes only the temporary box it created in that run.

### Stopping the box

After the session in a kept box (one you chose or named, or a new one made with `--name`), avm asks whether to stop it (since 0.7.42; before, the box was always left running):

```
Stop box dev1? [y/N]
Stopping box dev1
  stopped (4 s); start it again with: avm dev1
```

- **The default is your last answer** for the folder (`no` the first time; sessions without a folder, `--no-project`, share one answer of their own), so Enter repeats it. It is kept with the folder's other choices (see [Remembered choices](#remembered-choices)).
- **Escape or Control-C** leaves the box running and the remembered answer as it was.
- **`--stop` and `--no-stop`** answer beforehand: no question. `--stop` is remembered as an answer; `--no-stop` changes nothing.
- **A box other programs run in** (another terminal, or an application, through `agent-vm exec`) is not stopped and not asked about: `Box dev1 keeps running: 1 other program runs in it`. Programs the agent left running in the background are not counted, and a stop ends them.
- **A stopped box holds no memory** on the Mac, and nothing in it can change the folder afterwards. Starting it again takes a few seconds for a Linux box and longer for a macOS one.

`--dry-run` prints the same steps:

```
$ avm dev1 --agent claude --dry-run
avm would:
  offer to set one of: CLAUDE_CODE_OAUTH_TOKEN, ANTHROPIC_API_KEY
  ask to allow pack:anthropic in box dev1
  start box dev1
  check that claude is installed in the box
  share /Users/me/src/app (read-write)
  snapshot /Users/me/src/app
  run: agent-vm exec --tty --box dev1 --project /Users/me/src/app --env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 -- /bin/sh -c 'exec "$SHELL" -l -c '\''exec "$0" "$@"'\'' "$@"' sh claude
  ask whether to stop box dev1
  report what changed in /Users/me/src/app, then keep or undo it
```

## Linux boxes

Since 0.7.9 avm takes Linux images and boxes like macOS ones; every form on this page works with them. What differs:

- **The lists** show "Debian 13" where a macOS entry shows "macOS 27.0" (`guest` and `system` in `avm list --json`).
- **A temporary box is a matter of seconds:** `avm new deb-tools` makes it, starts it in about 3 seconds, and deletes it in about 1 when you leave.
- **The login shell is `bash`,** so it is `~/.profile` that applies (Debian's own adds `~/.local/bin` to the path when the folder exists, which it does in images made since 0.7.9). That folder is where `npm install --global` puts the agents in an image built with `Recipes/linux-node` and `Recipes/agent-clis`.
- **The agents are the same programs,** with the same hosts and secrets. Logging in inside a kept box works as in a macOS box: open the address the agent prints in your Mac's browser.
- **Starting needs no virtual machine slot,** so a Linux box starts beside two running macOS boxes.
- **The folder** behaves as a Linux box's shared folder does ([linux-boxes.md](linux-boxes.md#the-shared-folder)): file watchers in the box do not see the Mac's edits, and many small files are slow.

## New boxes

- **From the list:** its last section has `Temporary box from an image...` and `Kept box from an image...` (shown but not choosable when no image is ready). Either one shows the ready images (name, system, what the recipe installed), preselecting the one remembered for the folder; an image whose `agent-vm-guest` cannot run terminal sessions is shown with `needs agent-vm image update <image> --guest`. A kept box then asks its name, suggesting the folder's name (`app`, or `app-2` when taken). Escape in the image list or at the name goes back to the box list.
- **From the command line:** `avm new <image>` (temporary, `--temp` says so) or `avm new <image> --name <box>` (kept). The image, the name and `--allow`'s rules are checked before anything is made.
- **Temporary boxes** are named `avm-<image>-<6 hex digits>`. avm is their owner: the box stops when avm exits, however it exits (even `kill -9`), and `agent-vm box gc` (or the next `box list` or avm) deletes it. After the session avm stops and deletes it itself. Its logs are kept for 30 days (since 0.7.14): avm says where, and `agent-vm store logs` lists them.
- **Kept boxes** stay, with no owner, as `agent-vm box create` makes them.
- **Rules:** a new box's network is an allowlist of the agent's hosts (none for a shell or a command) plus `--allow`'s; nothing is asked. `--cpus N` and `--memory-gb N` set its size (default: the image's).
- **Two VMs at most:** macOS runs at most two macOS virtual machines at once, in any application, and starting a macOS box needs one of them. A Linux box needs none: the limit is not about Linux guests, and the message below names macOS boxes only. When none is free, avm says which of your boxes run (and whether a program uses one, or it is another avm's temporary box) and how to stop one, deletes the temporary box it just made, and exits 75; when you chose in the list, it shows the list again instead, where a running box can be joined without a slot.
- If the start fails otherwise, a temporary box that never ran is deleted; a kept one stays (`avm <box>` tries again).

## A box with the newest tools

```sh
avm new tools --refresh          # update the image's tools, then a temporary box from it
```

`--refresh` runs `agent-vm image update <image> --tools` before the box is made: the update steps of the image's recipes, such as the newest agents (a minute or two; never macOS, which takes a quarter of an hour and is updated with `agent-vm image update <image>`). One line shows what it is doing and for how long, with how long it took last time:

```
Updating the tools of tools  41 s (usually about 85 s): recipe 2 of 3, [1/1] Agent command-line tools, the newest
```

Control-C during the update cancels it: the update shuts its virtual machine down, the image is as it was, no box is made, and avm exits 130 once that is done (a few seconds).

avm never updates anything unasked: without `--refresh` the box gets the image as it is. If the update fails, the image stays as it was, no box is made, and avm says why (exit status 1; 75 when no virtual machine slot was free for the update). Boxes made from the image earlier say "needs recreate" afterwards. A temporary box is new every time; a kept one is not, which is one more reason to keep boxes only for a short while.

## Agents

`avm agents` lists what avm can run, and the state of each secret:

```
claude  Claude Code  (built-in)
    runs: claude    allows: pack:anthropic
    secrets (one of): CLAUDE_CODE_OAUTH_TOKEN set; ANTHROPIC_API_KEY missing
    Or log in inside a kept box: /login in Claude Code, then open the address it prints in this Mac's browser.
codex  Codex  (built-in)
    runs: codex    allows: pack:openai
    secrets (optional): OPENAI_API_KEY missing
opencode  opencode  (built-in)
    runs: opencode    allows: opencode.ai, models.opencode.ai
```

A secret's state is `set`, `missing`, or `asks`: stored by another build of agent-vm, so macOS asks on this Mac's screen before this one reads it.

| Agent | Needs in the box | Signs in with |
|---|---|---|
| Claude Code | `claude` (Recipes/agent-clis), hosts `pack:anthropic` | `CLAUDE_CODE_OAUTH_TOKEN` (from `claude setup-token` on this Mac, for a Claude subscription) or `ANTHROPIC_API_KEY`; or `/login` inside a kept box. avm sets `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` and `SSH_CONNECTION` (so that Claude Code takes the session for a remote one and copies by asking the terminal, which is how the text reaches your Mac; left alone, in a macOS box it writes the box's own clipboard. It also prints a login address where it would open a browser), and with the token it marks Claude Code's first-run screens done (`"hasCompletedOnboarding": true` in the box user's `~/.claude.json`), since they ask for a login method even when the token is set. Your Claude login on this Mac is not visible in the box. |
| Codex | `codex`, hosts `pack:openai` | `OPENAI_API_KEY` (optional), or `codex login --device-auth` inside a kept box (a ChatGPT account works). avm sets `SSH_CONNECTION`, as for Claude Code. |
| opencode | `opencode`, hosts `opencode.ai` and `models.opencode.ai` | nothing for OpenCode Zen's free models; other providers need their key (`--secret`) and their hosts (`agent-vm box network --allow`). avm sets `OPENCODE_DISABLE_AUTOUPDATE=1`. |

- **Secrets:** when an agent needs one of its secrets, none is set, and your own `--env` or `--secret` does not give one of its variables, avm shows a list: set one of them now, or go on without (and log in inside the box). The value is pasted or typed at `Paste or type CLAUDE_CODE_OAUTH_TOKEN (not shown), then Enter:`, is never shown, and goes to your Keychain only, as `agent-vm secret set` stores it; it is never in an argument, a file or the output. The session reads it from the Keychain itself (`exec --secret`). The first of the agent's secrets that is set is the one passed, unless your own `--secret` or `--env` sets its variable; then yours is. When that secret was stored by another build of agent-vm (every ad hoc build counts as another), macOS asks on this Mac's screen before the session reads it (choose Always Allow; over SSH nobody sees the question), so avm shows a list first: use the value in the Keychain (Enter), go on without it, or set a new value.
- **Hosts:** a box in allowlist mode that lacks the agent's rules (compared as written: a box allowing `api.anthropic.com` is still asked about `pack:anthropic`) is asked about them; yes adds them, as `agent-vm box network <box> --allow` does, and a running box takes them at once. No leaves the box as it is, and the agent's connections are refused (`agent-vm box netlog <box> --denied` lists them). A box whose network is `off` gets a warning; an `open` box needs nothing.
- **Installed?** avm looks for the agent's command through the account's login shell, the way the agent is started, so it sees the same `PATH`. An agent installed by its own installer into a folder the login shell does not add to `PATH` (such as `~/.local/bin` without a line in `~/.zprofile`) reads as not installed; run it by its path instead: `avm dev1 -- /path/to/agent`.
- **Your own agents:** a file `Agents/<id>.json` in the agent-vm store, the id lower-case letters, digits, `.`, `_` and `-`. One named like a built-in agent replaces it; others follow the built-in ones, by id. The same object as an entry of `agents.json` next to `agent-vm`, without `id`:

  ```json
  {
    "name": "Aider",
    "command": ["aider", "--no-auto-commits"],
    "allow": ["api.anthropic.com"],
    "secrets": [{"env": "ANTHROPIC_API_KEY", "label": "Anthropic API key"}],
    "secretsNeeded": "one",
    "env": {"AIDER_CHECK_UPDATE": "false"},
    "setup": "mkdir -p ~/.aider",
    "login": "How to log in inside the box instead, if there is a way.",
    "install": "pip install aider-chat",
    "note": "Anything else worth knowing."
  }
  ```

  - `name` and `command` are required; `command` is a list of words, the first a command name or an absolute path.
  - `allow`: hosts, `*.domain`, `host:port` or `pack:<name>`, as `agent-vm box create --allow` takes them (not `public`).
  - `secrets`: each with `env` (the variable) and `label`, and `secret` when its Keychain name differs from `env`. `secretsNeeded` is `one` (offer to set one when none is set) or `optional` (the default).
  - `setup`: a shell script run in the session right before the agent, in the box, with its variables and secret set; its failure does not stop the agent.
  - A file that cannot be used is listed by `avm agents` with the reason, and only that agent is missing; the others still work. Unknown keys are ignored.
  - **Asked about once** (since 0.5.13). Such a file decides what a session is handed: the hosts a new box allows, a secret from your Keychain (under any variable name), and a script that runs with both. So before the first run of one of your own agents, avm shows the file's path, its command, its setup script, its variables, its hosts and the Keychain secrets it can get, and asks `Run it? [y/N]`. No runs nothing. Yes is remembered for the file as it is (`connect.json` keeps the agent's id and the SHA-256 of its file), so an edited file is asked about again, and so is one that replaces a built-in agent. The built-in agents are not asked about. `avm agents` marks an entry that will be asked about (`"agreed": false` with `--json`), and `--dry-run` lists the question as its first step. Read the file before saying yes to an entry someone else wrote.

## Snapshot and report

Before the session, avm snapshots a folder it shares read-write: an instant copy-on-write copy in the agent-vm store, recorded as a session (see the README's Sessions section; `agent-vm session list` shows them). The folder must be on the same volume as the store. The copy takes no space, but every file and folder is visited, so a very large folder takes minutes: after 3 seconds, and then every 10, a line says how far it is (`still copying ~/src: 412160 files and folders so far (Control-C stops; --no-snapshot runs without a snapshot; --git-snapshot copies only the git folders; either is then remembered for this folder)`), since 0.7.29.

After the session, avm lists what changed since the snapshot, on the whole window (since 0.7.43; before, a short report and a question, keep or undo it all):

```
  AgentVM  what changed in ~/src/app
  Session 20260926-101500-7c1e: 3 added, 1 modified in ~/src/app; review first: 1 high, 1 medium
    1 program in box dev1; 2 hosts, 48.1 kB sent, 0 refused

  > [ ] HIGH    added     .git/hooks/pre-commit
        medium  added     tools/run              goes with tools/
    [x]         modified  README.md
    [ ]         added     notes.txt
    [ ]         added     tools/                 2 entries inside

  .git/hooks/pre-commit
  git hook: runs automatically on the next git operation

  Space mark to undo   a all   n none   Enter undo 1, keep 3   Esc keep all
```

- **One row for each change:** added, deleted, modified, new type (a file became a folder, say) or permissions. The **flagged** ones come first: those that run code later on this Mac (git hooks and configuration, agent configuration, build scripts, package manifests, executables, links leaving the folder), `HIGH` before `medium`. Under the rows are the whole path of the row under the cursor and why it is flagged.
- **Space** marks the row under the cursor to undo, or takes the mark off; **`a`** (or `u`) marks every row and **`n`** none. Arrows, Page Up and Down, Home and End move.
- **Enter** undoes the marked entries and keeps the rest; the last line says what it would do now (`Enter undo 1, keep 3`). What is undone is put back from the snapshot, and what the agent left there is kept in the session's folder, never deleted. With every row marked it is an undo of the session (`agent-vm session undo` without options); with some, `agent-vm session undo <id> --path ...`, and the rest can still be undone later. If something cannot be put back, avm lists it and says how to retry.
- **With nothing marked, Enter keeps everything,** and so do Escape and Control-C: nothing is undone without a mark. The session is ended and its snapshot kept, so the run can still be undone later: `Kept. Undo later with: agent-vm session undo <id>`.
- **A folder that was added, deleted or replaced as a whole is one row** (`2 entries inside`), undone as a whole. An entry inside it is listed only when it is flagged, without a box: it goes with its folder.
- **Afterwards** the summary line stays on the terminal, with what was done.
- **Without cursor control** (`TERM=dumb`) there is no list: avm prints the summary and the first 10 flagged changes, and asks `k) keep the changes  r) show every change  u) undo them all [K/r/u]`. Single entries are then undone with `agent-vm session undo <id> --path <entry>`.
- **No changes:** `No changes in ~/src/app.`, and the snapshot is discarded. When something in the folder could not be examined, the report says so and the snapshot is kept, since a change may have been missed. It is also kept when avm warned that the box still shares the folder, since a file can still change.
- **A box left running** has the folder taken away before this list is shown, so a program the agent started in the background can no longer change files. When that cannot be done (another program of yours still runs on the folder there), avm warns that the box still shares the folder, and files can still change: stop what runs on it there before you undo, or have avm stop the box ([Stopping the box](#stopping-the-box)), which comes before this list. What avm can see is other programs that run in the box through `agent-vm exec` (another terminal or an application); when there are any, it asks before undoing.
- **When no snapshot can be taken**, avm says why and asks:
  - another session is already active for the folder (another avm, or an application): its snapshot covers this run too, so going on is the default. This run then has no report of its own: what it changes shows in that session's report, and an undo of that session takes it back too;
  - the folder is on another volume than the store, or the snapshot failed: going on means nothing can be undone, so stopping is the default.
- **A session that ends with a signal** (the terminal closed, `kill`): nothing is asked; the session is ended, kept for undo, and avm exits with 128 + the signal. A Control-C while the report is made or the undo runs takes effect after that step, never halfway. A Control-C while the snapshot is taken stops the copy (since 0.7.29; before, it waited for the copy to end): what was copied is removed, no session is made, nothing is run, and avm exits with 130.
- **Kept snapshots take space** as the folder changes: build output that is rebuilt and test files that are deleted stay in every snapshot taken before, and deleting them from the folder frees nothing while a session holds them. `agent-vm session usage` says what each folder's sessions hold and what discarding them frees (since 0.8.13); `agent-vm session discard --older-than 7` frees those that ended more than a week ago, and `agent-vm store sessions --discard-after 7` makes that happen on its own at the end of every session. Since 0.9.0, build output can be left out of the snapshot altogether ([Build output left out of the snapshot](#build-output-left-out-of-the-snapshot)).


### What is snapshotted, per folder

avm does not ask what to snapshot. It uses what the folder was last run with, shows it, and lets you change it (since 0.7.36):

- **Three choices:** the whole folder (what a folder avm has not seen starts with), the git folders only, or none.
- **The list of boxes shows it** as a section of its own above the boxes, with every choice, the current one marked, and what it means; **Tab** goes to the next choice:
  ```
  Snapshot  what is copied of the folder first, to report and undo changes
     whole folder   [git folders only]   none    Tab changes
    every .git folder only: fast for a huge folder; working files are not covered
  ```
- **When the box is named** (`avm dev1`, `avm --box dev1`, `avm new <image>`) there is no list of boxes, so the list of what to run has the same section and Tab works there.
- **`--whole-snapshot`, `--git-snapshot` and `--no-snapshot`** say it on the command line. The list then only shows it (`none (--no-snapshot)`), as it does for `--read-only`.
- **It is remembered when the session starts,** with the box and what ran (see [Remembered choices](#remembered-choices)), for exactly that folder: a folder inside it or above it has its own. A read-only run takes no snapshot and leaves what is remembered as it was.
- **When no list is shown** (`avm dev1 --shell`) and the folder's choice is not the whole folder, one line says so before anything is done: `Snapshot of ~/src: none, as remembered for this folder (--whole-snapshot, --git-snapshot or Tab in the list of boxes changes it)`. A run without a snapshot is never silent.
- **A folder set to the git folders that has none:** avm says so and asks whether to go on without a snapshot, each time.
- `avm list` shows the choice after the remembered box, and `avm list --json` has it as `remembered.snapshot`: `whole`, `git` or `none`; absent means the whole folder.

### Build output left out of the snapshot

Since 0.9.0, a whole snapshot leaves out what `agent-vm session exclusions` saved for the folder (AgentVM.app sets it in its exclusions window; `agent-vm session scan --project <folder>` lists what looks like build output, with sizes). avm has no option of its own for it: it takes the saved list, and the snapshot line says what was left out: `Snapshot of ~/src/app taken (session 20261125-101500-7c1e)`, then `left out of the snapshot: .build, node_modules; undo will not restore them`.

- **What is left out is not reviewed for undo:** it is not in the list of changes, and no row can undo it. Rebuild it instead.
- **What would run later is still seen.** The summary line says how many entries changed there and how many to review (`in what was left out, 1204 entries changed, which undo cannot restore; review: 1 high: agent-vm session report <id>`), and `agent-vm session report` lists those with a medium or high flag, judged as if the agent added them.
- **The git folders only** (`--git-snapshot`) leave nothing out, whatever is saved.

### A snapshot of the git folders only

`--git-snapshot` (since 0.7.34) snapshots only the git folders: every entry named `.git` under the shared folder, with what is in it. It is meant for one large folder that holds many repositories, where the whole snapshot takes minutes. Measured on a folder of 114 GB with 133 repositories and about a million files: 9 seconds against 100 for the snapshot, 7 against 24 for the report, 9 against 76 to discard it.

- **What it covers:** the repositories' own files: commits, branches, the index, hooks, configuration. The report lists what changed there and flags what runs code later on this Mac (a hook, `core.fsmonitor`); undo puts those folders back, so history an agent rewrote, a branch it deleted or a hook it planted is undone.
- **What it does not cover:** working files. They are not in the snapshot, so they are neither reported nor undone: uncommitted work, files git ignores, and files outside any repository are as the agent left them. After an undo, git can restore tracked files from the last commit (`git status`, `git restore`).
- **How the git folders are found:** by listing folders, never through a symlink or into another volume. A worktree's or submodule's `.git` file is taken as well. A folder that cannot be read is named when the snapshot is taken and in every report, since git folders inside it are not covered. A folder without any git folder is refused: avm says so and asks whether to go on without a snapshot.
- **A repository that is deleted whole** gets its git folder back by undo, which makes the missing folders above it again, at any depth (since 0.7.35; before, undo said which could not be restored until the folder was made by hand). Its tracked files then come back with `git restore .`; files git did not hold do not.
- **How to work with it** (what to do before a session, how to read the report, what to expect after an undo, for an agent that may commit and for one that should not): [git-snapshots.md](git-snapshots.md).
- `agent-vm session start --git-only` is the same for a session started by hand; `agent-vm session undo --whole-tree` is refused for such a session.

## The list

```
             _                         _   __     __ __  __
            / \     __ _   ___  _ __  | |_ \ \   / /|  \/  |
           / _ \   / _` | / _ \| '_ \ | __| \ \ / / | |\/| |
          / ___ \ | (_| ||  __/| | | || |_   \ V /  | |  | |
         /_/   \_\ \__, | \___||_| |_| \__|   \_/   |_|  |_|
                   |___/
                         project ~/src/app

  Choose a box   type to filter

  Snapshot  what is copied of the folder first, to report and undo changes
    [whole folder]   git folders only    none    Tab changes
    every file: any change is reported and can be undone

  Running
  > dev1                   dev-agents  running  project ~/src/app
    avm-dev-agents-3f2a91  dev-agents  running  project ~/src/lib, temporary, ends with process 4711
  Stopped
    try1                   dev         stopped
  New box
    Temporary box from an image...                 deleted when you leave
    Kept box from an image...

  Up/Down move   Enter choose   Tab snapshot   Esc quit
```

- **The whole window** (since 0.7.42): every list of avm's (the boxes, the images, what to run, an agent's secrets) takes the terminal window, on the terminal's alternate screen, and gives it back when you have chosen: what was on the terminal before is there again, and under it a line for each choice made (`Box dev1`, `Snapshot: git folders only`). The last line of the window names the keys. In a window too small for it (fewer than about 24 rows, or narrower than the banner) the banner is left out and the first line says `AgentVM` and the folder. The questions (`[y/N]`, a new box's name, a secret) are asked on a line, as before.

- **Rows:** every box that is not stopped comes first, with the folder it shares, how many programs run in it, and, for a temporary box, the process whose exit stops it. Then come the stopped boxes, then the two New box rows.
- **Shown but not choosable:** an unresponsive box, and a temporary box that is stopping for good.
- **Not shown:** a temporary (disposable) box that has stopped. It is either garbage or another program's box about to start.
- **Keys:**

  | Key | Does |
  |---|---|
  | Up, Down, Control-P, Control-N | move |
  | Page Up, Page Down | move by a page |
  | Home, End | first or last row |
  | typing | filters: every word must appear in the row, in any case |
  | Backspace, Control-U, Control-W | edit the filter |
  | Enter | choose |
  | Tab | the next snapshot choice, in the list of boxes, or of what to run when the box was named (see [What is snapshotted, per folder](#what-is-snapshotted-per-folder)) |
  | Escape | clear the filter; with no filter, quit (status 130) |
  | Control-C | quit (status 130) |
  | Control-D | quit, when the filter is empty |

- **Preselected:** the box remembered for this folder (or `Temporary box from an image...` when a temporary box was), else the first running box that already shares it.
- **Escape is a lone ESC with nothing after it for 50 ms.** Over a slow connection an arrow key's bytes can arrive further apart than that; they are then taken as Escape, then text for the filter.
- **Without a terminal** (stdin or stdout not a terminal), avm prints the list and exits 64.
- `avm list` prints the same rows, then the ready images for a new box, and needs no terminal. `--json` has `boxes` and `images` (each image's `name`, `guest`, `system`, `macOSVersion`, `description`, `offered` and `reason`; each box has `guest` and `system` too, since 0.7.2: `guest` is `macos` or `linux`, `system` the system in words, and `macOSVersion` is null for a Linux image).

## Remembered choices

The box (or, for a temporary box, its image) and what ran, chosen for each folder, are kept in `connect.json` in the agent-vm store (`~/Library/Application Support/agent-vm`, or `$AGENT_VM_HOME`). The file is private (mode 0600) and holds the 200 most recent folders. It records folder paths, box or image names, what ran (an agent's id or `shell`; a command after `--` leaves it as it was), whether the folder was shared read only, what was snapshotted of it (since 0.7.36) and whether the box was stopped afterwards (since 0.7.42); nothing secret. It also keeps which of your own agents you agreed to run (the id and the digest of its file). A missing or damaged file counts as empty and is replaced the next time: the lists start at the top, and your own agents are asked about again. `--dry-run` and `--no-project` runs are not remembered.

`avm list --json` shows it:

```json
{
  "boxes" : [
    {"activeExecs" : 0, "image" : "dev-agents", "name" : "dev1", "offered" : true, "ownerPid" : null,
     "project" : "/Users/me/src/app", "projectReadOnly" : false,
     "projects" : [{"path" : "/Users/me/src/app", "programs" : 1, "readOnly" : false}],
     "reason" : null, "state" : "running", "temporary" : false}
  ],
  "project" : "/Users/me/src/app",
  "projectProblem" : null,
  "remembered" : {"at" : "2026-09-26T10:15:00Z", "box" : "dev1", "launch" : "shell", "readOnly" : false, "snapshot" : "whole", "stop" : false, "target" : "box"}
}
```

`offered` is false, with a `reason`, for the rows the list shows but does not let you choose. A running box's `projects` lists every folder it shares, with the programs started on each that still run (since 0.7.48; a Linux box shares several); `project` and `projectReadOnly` name the first. `projectProblem` says why the folder cannot be shared; `project` is then null.

## Exit status

| Status | When |
|---|---|
| the program's | a session ran: what `agent-vm exec --tty` returned (the program's, 128 + a signal, 125 when exec itself failed, 126 or 127 when the program could not start) |
| 0 | `list`, `agents`, `--dry-run` |
| 1 | avm could not connect: no such box, a temporary box that is not running, a folder that cannot be shared, a box that did not start, an agent not installed in the box, a refused share, no snapshot and you chose not to go on; `avm agents` when `agents.json` next to agent-vm cannot be used |
| 64 | options that do not go together, a bad `--secret` or `--env`, an unknown agent, or no terminal for a list or the session |
| 75 | no free VM slot for a new or stopped box (macOS runs at most two macOS virtual machines at once) |
| 130 | a list or a question was quit (Escape, Control-C) |
| 128 + n | signal n ended avm, for example 143 for SIGTERM, or 129 when the terminal closed during the session |

Errors go to stderr, prefixed with the name avm was started as (`avm:` or `agent-vm connect:`).

## Terminals

- **Copying from an agent** (since 0.7.24): select in the agent's interface with the mouse and copy as the agent has it (Claude Code and opencode copy when the button is released; Control-C with a selection and `/copy` work too). The text is on your Mac's clipboard, in any terminal. avm takes text only, only while you are using the session (a key or the mouse within the last 2 seconds), and never lets the box read your clipboard; `--no-clipboard` turns it off (see the README's Boxes and exec section). Command-C belongs to your terminal and copies what the terminal has selected, which is nothing while the agent has the mouse. To select in the terminal itself, hold Fn while dragging in Terminal (or turn off View > Allow Mouse Reporting), Option in iTerm2, Shift in Ghostty, kitty, WezTerm and VS Code; then Command-C works as everywhere.
- `NO_COLOR` set to anything (see no-color.org) turns off bold, dim and reverse video; the selected row is still marked with `>`.
- With `TERM=dumb`, or no `TERM` (an Emacs shell buffer, some CI terminals), nothing moves the cursor and no list takes the window. The list becomes a numbered menu read as a line:
  - a number chooses that row;
  - Enter chooses the preselected row;
  - other text filters the rows, which keep their numbers;
  - a Tab, then Enter, goes to the next snapshot choice in the list of boxes (or of what to run, when the box was named);
  - `q` or the end of input quits.
- **A window closed without ending its programs:** a terminal can close a window and keep its programs running (seen once with Ghostty 1.3.1, until the application quit). The session then goes on unseen and the box keeps its folder, so avm refuses another folder there and points to the exec log: `agent-vm box execlog <box> --json` gives the session's `hostPid`; `kill` on that process id ends it.
- **If avm is killed** with SIGKILL while its list is showing, nothing can put the terminal back; type `reset` (the list's screen stays as well; `reset` leaves it in most terminals, and `printf '\033[?1049l'` does in the others). The same goes for a killed session (`kill -9` on avm): the program in the box keeps running, and its `agent-vm exec` is left without a terminal. `agent-vm box execlog <box> --json` gives that exec's process id (`hostPid`).

## Completion

zsh, bash and fish complete avm's box names (`avm to <Tab>`, `avm to --box <Tab>`), the images a new box can be made from (`avm new <Tab>`: ready images whose `agent-vm-guest` runs terminal sessions) and agent ids (`--agent`, after `to` or `new`), read from the store when you press Tab; a store that cannot be read completes nothing. The scripts do not know that `to` is the default, so `avm <Tab>` offers only the subcommands (`to`, `new`, `list`, `agents`, `help`). Install the script once:

```sh
mkdir -p ~/.zfunc && avm --generate-completion-script zsh > ~/.zfunc/_avm
# in ~/.zshrc, before compinit:  fpath=(~/.zfunc $fpath)
avm --generate-completion-script bash > ~/.avm-completion.bash   # bash: source it in ~/.bashrc
avm --generate-completion-script fish > ~/.config/fish/completions/avm.fish
```

`agent-vm --generate-completion-script zsh > ~/.zfunc/_agent-vm` does the same for `agent-vm connect` and every other command.

## For applications

`agent-vm connect <box> --shell --no-project` opens a login shell in a box on a terminal, for example to log in to an agent's account inside a kept box; an application can open Terminal on that command. An application that ships agent-vm can make an `avm` symlink next to its copy, as `Scripts/build.sh` does.
