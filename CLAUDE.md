# wingsuit

Menu-bar Mac app: Claude (Haiku by default) operates the Mac by voice or text. Read `README.md` first.

- `Sources/SuitCore`: AppKit-free and tested. `Risk` (what needs a yes), `Tools` (the MCP catalog Claude
  sees), `Outline`, `Keys`, `Support`, `LineSocket`, `JSON`,
  `Agents` (who is calling, from code signatures), `RunLog` (task logs), `Relay` (cards on the user's phone: the question,
  the signature check, the server), `AdminOnly` (files an agent can't change, and `AgentTrust`, which is one).
- `Sources/wingsuit-mcp`: one binary, three jobs. `--socket` is the relay that the app's own `claude` starts;
  `wingsuit mcp` is the MCP server for other agents; the rest is the shell command (`do`, `look`, `act`, `logs`).
- `Sources/Wingsuit`: `SuitController` (turns, tools, approvals), `Seats` (one per caller; `Job` is a
  handed-over task, `AgentCall` one call, `Question` the card that is up), `FilePanel` (Open and Save dialogs), `AX` (reads windows, hands out refs),
  `Hands` (mouse and keyboard, watches for the user), `Shots`, `ClaudeSession`, `Bubble`,
  `PointerOverlay`, `Orb`, `SpeechIO`, `Hotkeys`, `SuitPrompt`.

## Rules

- **Approvals live in code, never in the prompt.** A change to what Claude can do needs a matching rule and
  test in `Risk`. Allow has no keyboard shortcut on purpose: Claude can press keys.
- A yes from the relay counts only with the signature of the phone, or of its companion in `keyFile`, over exactly the text and `ref` that were sent. The key and the
  settings have to pass `AdminOnly`: an agent runs as the user, so anything the user can write proves nothing. A new way to
  answer needs a test in `RelayTests` for each way to fake it.
- Agents work without questions only with `agents.json` (`AgentTrust`), which has to pass `AdminOnly` too. Never add another way
  to switch their questions off: not in the menu, not in the user's settings, not in a tool. To try it in a debug build:
  `WINGSUIT_AGENTS=<agents.json>` and `WINGSUIT_AGENTS_ANY_OWNER=1`.
- Two sockets. `suit.sock` must keep refusing callers the app didn't start (`peerIsDescendant`). `agents.sock`
  must keep refusing anything but our own signed helper (`peerIsHelper`), and every agent goes through
  `admit`. Agents never get `run_script`. Test hooks stay inside `#if DEBUG`.
- Every synthetic event goes through `Hands.post`, which marks it, or Esc-Esc and take-over detection break.
- Without `relay.json` nothing may behave differently. With it a card can be up for an hour, so whatever waits on one has
  to cope: agents get `stillWaiting` and come back with `task_result`, cards queue in `cardIsFree`, and `changed(since:)`
  checks the step is still the one that was approved.
- Accessibility calls block: run them with `reader.on { }`, never on the main thread.
- Test on throwaway windows (Calculator, a new TextEdit document, Chrome with `--user-data-dir`), one
  window at a time. The user's own windows hold private things: don't read them or capture the full screen.
- To test a relay next to the installed app, run the debug build with `WINGSUIT_RELAY=<relay.json>`,
  `WINGSUIT_RELAY_ANY_OWNER=1` (skips the ownership rule), `WINGSUIT_TESTING=1` (no hot key, cards in the corner; 60 makes an
  hour a minute) and `CFFIXED_USER_HOME=<short folder>` (its own sockets and logs). All but the last only work in debug builds.
- `Scripts/bundle.sh` signs with the Developer ID so macOS keeps the permissions across rebuilds.

## Improving it from logs

`wingsuit logs 7` first, then the JSON lines behind it. Fix what failed or was slow, then run the same job again
and compare. Never log typed text or window contents. Write what you measured in `docs/performance.md` (public: no
file names, no window contents), and keep what is expected apart from what was measured.

## Found the hard way

- Claude Code ends an MCP tool call that is silent for 30 minutes, whatever the tool says. `ClaudeSession` sets the server's
  `timeout`, or a job would lose its step while the question is still on the phone.
- An unanswered card used to come back as "the user said no", so an agent gave up on somebody who was away. `Answer`
  keeps silence, a locked screen and a no apart; test for `.allowed`, never for "not no".
- With Stage Manager on, a window that isn't in use is only a thumbnail in the window list, while Accessibility gives its
  real size. `Parked` compares the two; bring the window forward and wait until it stands still before taking a picture.
- CoreGraphics types in `SuitCore` crash the release compiler (debug builds are fine). Pass plain numbers.
- A step that opens a dialog has to wait for the dialog before the next step's keys land. `settle` does that.
- Open and Save dialogs have stable identifiers (`open-panel`, `save-panel`), so one `files` step beats ten clicks.
- Haiku checks folders with `ls` before using a path. Asking the user about that wasted whole jobs, so `Risk.onlyLooks`
  parses the command and lets pure looking through.

- Chrome builds its page tree only after `AXEnhancedUserInterface` is set; the call returns an error and works
  anyway. Electron wants `AXManualAccessibility`. Both need a moment, so the first read waits for the page.
- Calculator keeps only the first character of a multi-character key event: type one at a time.
- Claude may click a list open before it uses `pick`, and pressing an open list closes it. `pick` looks first. A closed web
  list still names its current choice, so one item alone isn't an open list.
- Sending keys isn't the same as text arriving: a browser under load lost the first letters and the job reported success.
  `type` reads the field back (`Typed.landed`) and tries once more.
- An app's name isn't enough to find it: asking for "Chrome" took the user's own browser instead of the test copy in use.
  `find(app:)` tries the current app first, then the one in front.
- Web pop-up options carry their name in AXValue, native ones in AXTitle.
- Chrome reports text that is scrolled out of view as a zero-height sliver, not as off screen. A whole read has to
  accept those, or it stops at the fold without saying so.
- The `claude` CLI saves a long tool result to a file and gives Claude the path. `look` sets
  `anthropic/maxResultSizeChars` and the app sets `MAX_MCP_OUTPUT_TOKENS` so a whole page arrives as text.
