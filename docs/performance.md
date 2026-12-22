# How well Wingsuit does

Numbers from the task logs of real jobs, and what they changed. Newest first. `wingsuit logs 7` prints the basics;
the rest was worked out from the JSON lines behind it.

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
