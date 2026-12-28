# Wingsuit

A small Mac app that lets Claude use your computer for you, in the spirit of OpenAI's Skydive. Hold
⌃Space and say what you want, or tap it to type. Claude reads the window in front, clicks and types in
your real apps, and shows a ring around what it is about to touch.

https://github.com/user-attachments/assets/1616a04f-5e0c-4808-86e9-a9595e0afacd

The app windows were recorded while Wingsuit worked. The form is made up, the terminal is drawn, and sped-up
parts say so on screen.

It runs on **Claude Haiku 5.5**, the cheapest Claude model, through your Claude Code login, so there is
no API key. In testing, most tasks would have cost $0.0003-0.003 at API prices and took 2-12 seconds. Reading a very long page whole
cost up to $0.008.

## Use it

| | |
|---|---|
| Hold ⌃Space | Talk; let go to send. Answers to spoken requests are read aloud (menu toggle) |
| Tap ⌃Space | Open the bubble and type |
| Esc twice, anywhere | Stop. Nothing more is clicked or typed |
| Esc in the bubble, or ✕ | Close it, and stop |
| Click or type yourself while it is acting | It stops that batch of steps and checks with you |

Things to try: "what is this?" with the pointer on something, "make a note with ...", "fill in this form",
"open YouTube and find ...", "show me how to ..." (it points, you click).

The menu-bar icon has: what it asks you before doing, the model, reading aloud, open at login, and what
the current conversation would cost at API prices.

## Install

Needs macOS 15 on Apple silicon, Xcode, and the `claude` CLI, signed in.

```sh
SIGN_IDENTITY="Apple Development: You (ABCDE12345)" Scripts/bundle.sh   # build, sign, install to ~/Applications, launch
```

`security find-identity -v -p codesigning` lists your identities; the script's default is the author's. To let
other agents in, also put your own team ID in the `peerIsHelper(team:)` call in
`Sources/Wingsuit/SuitController.swift`: the app only answers a helper signed by that team.

Then turn Wingsuit on in System Settings ▸ Privacy & Security: **Accessibility** (needed), **Screen
Recording** (only for pictures of a window, asked the first time), Microphone and Speech Recognition
(asked the first time you talk).

## Let other agents use it

Claude Code, the Claude app, OpenCode and anything else that speaks MCP can use the Mac through Wingsuit.

```sh
claude mcp add -s user wingsuit -- ~/.local/bin/wingsuit mcp    # Claude Code
wingsuit do "make a note titled Groceries in Notes" --app Notes  # any shell or script
```

For other apps, add an MCP server with the command `wingsuit` (full path) and the argument `mcp`.
`do_task` hands a whole job to Haiku and returns its report, so an expensive model doesn't spend its own
tokens on clicking. `look`, `act` and `open` give an agent direct control.

- The first time an agent calls, a card names it (from its code signature, not from what it says) and asks
  whether to let it in: don't, this time, or always. The menu lists the ones you always allow.
- Agents get the same Allow cards for risky steps, and at least the "risky" level even if you turned cards
  off for yourself, unless an administrator [trusts them](#a-mac-that-belongs-to-its-agents). They can't run scripts themselves, and a job that wants one asks you, unless it only looks.
- An agent waits for a pause in your own typing before it acts. After you press Esc twice it has to be let
  in again.

## A Mac that belongs to its agents

On a Mac that only agents use, nobody may be there to press Allow. An administrator can switch the questions off for
every agent on that Mac, with `/Library/Application Support/Wingsuit/agents.json`:

```json
{ "ask": "never" }
```

**Think twice.** Any agent, and any program that starts the `wingsuit` command, can then click, send, delete, pay and run
commands in every app you are signed in to, without a question. That includes an agent that a website or an email has
tricked. Nobody has to let agents in any more either.

- Wingsuit ignores the file, and says so in the menu, if you could change it without an administrator's password. An agent
  works as you, so it could otherwise write the file itself.
- Password fields stay closed, a locked screen stops everything, and after Esc twice an agent has to be let in again.
- "Every step" in the menu still asks about every step, agents included.
- Take the file away and agents ask again from their next step.

## Answering from somewhere else

A card is no use on a Mac without a screen, or when you are out. Wingsuit can also hand each card to a small server
on the same Mac, which shows it on your phone. The first answer counts and the other card closes. This is off
unless you set it up, and Wingsuit doesn't come with a server or a phone app: this is what they have to do.

An administrator creates `/Library/Application Support/Wingsuit/relay.json`:

```json
{ "url": "http://127.0.0.1:8420", "keyFile": "/Library/Application Support/YourServer/phone.json" }
```

`keyFile` holds the public half of a P-256 key that lives in the phone, as X9.63 in base64url without padding:
`{ "owner": "BMhV…" }`. If you also answer on a second device, add `"companion": { "owner": "…" }` with its key: a
yes from either one counts. An agent works as you, so what you can change, it can change too. That is why Wingsuit ignores
both files, and says so in the menu, in `wingsuit status` and in the logs, if you or everyone can write to either
one or to any folder above it. Links don't count either. The server should run as its own user. The url has to be
on this Mac, and Wingsuit reads both files again for every card.

Every call carries the header `x-mini: 1`, which a web page can't send unless the server lets it.

| Call | |
|---|---|
| `POST /agent/ask` | `{ agent, mac, kind: "permission", title, detail, options: [{ id, label }], faceId: true, ref, minutes: 60, shot? }`, answered with `{ id }`. `title` is at most 200 characters and `detail` 4,000 (UTF-16), and both have to reach the phone unchanged |
| `GET /agent/ask?id=…&wait=45` | `{ state, answer? }`, as soon as there is an answer or after `wait` seconds. `state` is `waiting`, or `answered` with `answer: { choice, sig? }`. Anything else ends the question without an answer |
| `POST /agent/ask/cancel` | `{ id }`: it was answered on the Mac, or nobody is waiting for it any more |

The options are the card's own buttons: `yes`, `always` when the card has it, and `no`. **A yes only counts with the
phone's signature**, so the server can't make one up: raw r‖s in base64url, P-256 with SHA-256, over the text
`answer|<ref>|<choice>|<hex sha256 of title + "\n" + detail>`. `ref` is random and new for every card. The phone should
ask for Face ID or a passcode before it signs, and sign what it shows. A no needs no signature. An answer that is
unsigned, changed, late or for another card counts as none, and the card on the Mac still works.

- With the question on the phone, a card stays up for 60 minutes instead of 3. An agent hears within a minute that its
  call is still waiting for you, and gets the result later with `task_result`. Other cards wait their turn.
- When the yes comes, Wingsuit checks that the window, the control or the typed text is still the one you were asked
  about, and waits for a pause in your typing. If it changed, the step isn't done.
- A step in an app comes with a small picture of that one window (`shot`, JPEG in base64), if Screen Recording is on.
  There is none while a password field is in use.
- A step too long to show whole is only asked on the Mac.
- A locked screen still stops everything.

The server sees the text and the pictures, and Wingsuit can't tell who is listening on that port. Keep the server
running, so nothing else can take its place.

## How it works

```
⌃Space ─▶ Wingsuit.app ── claude -p (stream-json, Haiku, no built-in tools) ─▶ wingsuit-mcp ─┐
             ▲   reads windows through Accessibility, clicks, types, draws the ring           │
             └────────────────────────── suit.sock ◀──────────────────────────────────────────┘
```

- **Text first.** A window becomes a short list: `[20] button "Send"`. A control keeps its number, so
  after a step Claude only gets what changed. That is why a cheap model does well at this, and why it is
  quick. A picture of the one window (never the whole screen) is the fallback.
- **Whole pages on request.** Normally only the part in view is listed. For a summary or a question about a
  page, Claude asks for all of it and gets it as running text (up to about 90,000 characters).
- **Seven tools:** look, act (a batch of clicks, typing, keys, menus, pop-ups, file dialogs, scrolling), open,
  run_script, point_at, wait_for_user, clear_pointer. See `Sources/SuitCore/Tools.swift`.
- **Pressing** goes through Accessibility when it can, which needs no mouse. Otherwise it moves the
  pointer, clicks, and puts the pointer back.

## What it can't do without you

The rules are in `Sources/SuitCore/Risk.swift` and run in the app, on the real control, key or command,
so a web page can't talk its way past them.

- It shows an **Allow** card before: controls labelled send, delete, pay, submit and the like; Return in
  chat apps and terminals; every AppleScript; every shell command except ones that only look (`ls`, `df` and
  the like); opening files that can run code; choosing a file in a browser, mail or chat app; saving over a
  file. The menu can change this to every step, or to nothing.
- It does nothing while the screen is locked, and says so. A card nobody answers closes after 3 minutes (60 when it is
  [also on your phone](#answering-from-somewhere-else)) and is reported as unanswered, never as a yes or as your no.
- It never types into password fields and never reads password managers, in any mode.
- Its own socket only answers the `claude` process it started itself. The one for agents only answers
  Wingsuit's own signed helper, and then only for agents you let in.

These rules catch the common cases, not every one. An unlabelled icon that deletes something, or a page
whose button says "Continue" and charges a card, would not be caught. Keep an eye on it.

**Privacy:** each request sends the front window's text to Claude, including the parts scrolled out of view when
Claude asks for the whole page, and a picture of it when Claude asks for one. Passwords are left out.
If you set up a server for your phone, it gets the cards and a picture of the window they are about.
The **task logs** (`~/Library/Application Support/Wingsuit/logs`, kept 30 days, only on this Mac) hold what was asked,
the steps with their labels and file paths, timings and Claude's reports, which can quote what was on
screen. Typed text and full window contents are left out.
`wingsuit logs` sums them up: what failed and what was slow. [docs/performance.md](docs/performance.md) has the
measurements so far and what they changed.

## Not done yet

- Voice hasn't been tested with a person at the microphone.
- It looks step by step; Skydive watches live video, so games and drawing apps are out of reach here.
- No wake word, no notarized DMG, no app icon.

## Development

```sh
swift test                        # approval rules, key names, outline, sizing
Scripts/qa-restart.sh             # debug build with test hooks (uses the terminal's permissions)
Scripts/qa.py ask "work out 48 x 17 in Calculator"
APP_PID=<browser> Scripts/qa-stop-teach.py    # Stop mid-typing, then a guided walk-through
```

## License

MIT, see [LICENSE](LICENSE).
