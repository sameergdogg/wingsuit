# How well Wingsuit does

Numbers from the task logs of real jobs, and what they changed. Newest first. `wingsuit logs 7` prints the basics;
the rest was worked out from the JSON lines behind it.

## 2026-12-23, filling in a web form

An expense form in a browser, asked for in one sentence: three text fields, a pop-up list, a choice of two, a note, a
submit button. Haiku 5.5, on a Mac that was busy with other work.

| | |
|---|---|
| All fields right | yes, checked in the page |
| Time from the request to the card before submitting | about 27 s |
| Cost at API prices | $0.0021 |
| Nobody answered the card | it closed after 3 minutes, nothing was submitted, and the report said so |

- The first `pick` in the list failed. Claude had clicked the list open one call earlier, and `pick` pressed it again.
- Now `pick` leaves a list alone that is already open. Click, pause, then pick: right in 3 of 3 tries at 1.7 to 1.9 s,
  against 2 of 3 at 2.2 to 3.1 s before. The exact failure from the job didn't come back in those tries, so the
  double press is the likely cause, not a proven one.

The same form an hour later, on a Mac under heavy load, went worse: the first field ended up with the last 12 of 20
letters, and the report still gave the full name. A step said "Typed 20 characters" because it had sent them, not because
they had arrived.

- Likely cause: ⌘A takes a detour through the browser and can land after the first letters, which it then selects for the
  next one to replace. It didn't come back in 20 tries with the old code, so that is a guess.
- Now an empty field isn't selected at all, a full one is waited for, and every step checks that its text arrived. Text
  that didn't is typed once more, and if that fails the step says so.
- Checked on a page that swallows the first letters: swallowed once, the field came out right (2.3 s); swallowed every
  time, the step reported it (3.0 s). On the normal form 20 of 20 were right, and a step with two fields took 2.0 s
  against 1.8 s before.

A third run filled every field in 9 s, then looked for its browser by name and got another copy of it that was also
running, so the right window went to the back. Now the copy already in use comes first.

After another agent's job, the user's own bubble opened saying "Clicking…" with a stop button, although nothing was
running. An agent's steps no longer write to that line.

## 2026-12-22, a video editor behind other windows

A desktop video editor whose player controls have no names, so those steps have to be clicked from a picture. The Mac
uses Stage Manager, and the user was working in a browser when the first two jobs ran. Haiku 5.5.

| Job | Result | Time | Cost at API prices |
|---|---|---|---|
| Open a project through the file dialog | done, first try; checked in the editor | 16 s | $0.0022 |
| Go to a timecode, export that frame with a set name, format and folder | gave up, nothing changed | 13 s | $0.0031 |
| The same, with the editor brought to the front first | done; the picture was checked | 27 s | $0.0060 |
| The same kind of job after the fix, starting behind another window | done; the picture was checked | 41 s | $0.0062 |

What it showed:

- Stage Manager keeps windows that aren't in use as thumbnails at the side. Wingsuit photographed the thumbnail, 151 by
  181 pixels, and Haiku had nothing to click on. It said so honestly instead of guessing.
- Now such a window is brought forward before the picture is taken, unless the user is typing in another app.
- The first version of the fix took the picture during the animation: 656 by 633 in one of three tries. Waiting for the
  full size still caught the overshoot, a few pixels off. Now the window also has to stand still for two readings: 6 of
  6 tries at the full 1265 by 930.
- A look with a picture takes about 1.2 s when the window was parked, and 0.1 s when it is in front, as before.
- In both successful exports Haiku's first try closed the dialog too early, and it started over by itself.
- 15 of the 41 s went to one harmless folder listing. No card was shown. *The cause isn't known yet.*

## 2026-12-22, a 360 video editor by picture

The editor below, with the screen unlocked. Most of its buttons have no name, so the text of the window says little and
the job has to be done from screenshots.

| Job | Result | Time | Cost at API prices |
|---|---|---|---|
| Import a clip through the file dialog and open it for editing, no hints about the layout | done, first try; checked against a separate screenshot | 52 s | $0.0038 |
| Set the shape, trim, turn the view | stopped after 3 s: the user was using the mouse | 3 s | $0.0006 |
| The same again | never started: nobody was there to press Allow | | |

What it showed:

- Working from pictures alone is possible: a clip imported and opened without one named button.
- 29.5 of the 52 s was a single `wait`. The import had finished long before, but it only changed the picture, and a wait
  only looked at the text. Now a wait compares small grey thumbnails (`Glance`) when the last look needed a picture, and
  a result waits briefly for the picture to settle.
- Handing back the mouse worked as it should.

*Not measured yet: the same job with `Glance`, how many clicks miss while trimming, and whether `wait gone` sees an
export finish.*

## 2026-12-22, second look: where the time goes

The same 12 requests as below (video editing in a desktop app, a browser, Finder dialogs), Haiku 5.5.

| | |
|---|---|
| Requests that ran to the end | 12 of 12. That means "reported back", not "did all that was asked": in 4 of them the user turned a card down |
| Cost at API prices | $0.040 in total, $0.0007 to $0.013 each |
| Time per job | 4 to 81 s, 230 s in total |
| ... inside Wingsuit's own steps | 134 s (58%) |
| ... Claude thinking | 96 s (42%), about 1.1 s per call |
| Steps per `act` call | 2.7 on average, up to 11 |

**The model isn't the slow part, the waiting is.**

- 37 of 47 `act` calls ended in a `wait` step, though every step already settles by itself. Those waits took 60 s, a
  quarter of all job time.
- 19 of 47 were followed by a `look` at the same window, 12 of them only to get a picture. Each costs a round trip.
- Haiku was told in the tool description not to add waits. It did anyway, so the fix is in code.

Changed:

- A short wait ends as soon as the screen has been still for 0.3 s (`Patience`).
- If the last look needed a picture, the next result brings one along.
- `wait` can name what it is waiting for (`until`, `gone`), for exports and downloads that take minutes.

*Not measured yet: the same jobs with these changes. Until then the saving is an expectation, not a result.*

## 2026-12-22, first try at a 360 video editor

The job: have an agent open, trim and export clips in a 360 video editor that has almost no labelled controls. The
Mac was locked and nobody was there, which turned up four faults before the first click:

| Fault | Before | Now |
|---|---|---|
| The card nobody could see | blocked the agent for 3 minutes | answers in 26 ms and says the screen is locked |
| No answer | reported as "the user said no, don't try again" | reported as no answer |
| `status` | said ready | says the screen is locked, or that a card is waiting |
| Refusals before the first step | missing from the log | counted, with how each card ended |

The editing itself was done with a separate program that reads the camera's files directly. The first runs with the screen
unlocked are above.

## 2026-12-22, first real jobs

| Tool | Calls | Failed | Median | Slowest |
|---|---|---|---|---|
| act | 47 | 4 | 2.7 s | 7.3 s |
| look | 25 | 0 | 0.1 s | 0.7 s |
| run_script | 3 | 3 | 0.1 s | 0.2 s |
| open | 1 | 0 | 0.7 s | 0.7 s |

- All 3 scripts were turned down, and all of them mostly looked (`ls`). Pure looking no longer asks (`Risk.onlyLooks`).
- The 4 failed `act` calls: one card turned down, one where the user took the mouse, one control that was gone, and
  one made-up step (`look`, now accepted).
