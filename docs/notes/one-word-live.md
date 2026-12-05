# One meaning for "live" — 2026-12-05

> A design note from the engineering record.

`v.live` (SPEC N62) keeps an open page following the data: after a write,
the page's view runs again, and its answer goes to the open tabs if it
changed. When it merged, "live" already named something else in m0. `m0 new
--template live` wrote a producer: state stepped on a clock, on a thread of
its own, pushed to every tab, with no write involved. The template is now
`producer`, and "live" names one thing in m0: a page that follows the data
(DECISIONS D74).

## Why the template moved, not the method

- **The method's name is the one an agent guesses.** Phoenix marks a `GET`
  route live with one line in its router, `live "/thermostat",
  ThermostatLive`, and `v.live(TASKS)` is the same line in m0's table.
  Phoenix's "live" also means a process per tab with client events, which
  m0 doesn't have, and the docs say what `v.live` does.
- **The template's name already misled agents.** In the October agent runs
  ([what-the-agent-runs-asked-for](what-the-agent-runs-asked-for.md)), the
  task's sender was a request, and every run chose `live` and deleted about
  half of it, because its producer is a timer. `board` was added for that
  task, but the word stayed on the producer. Today an agent asked for a page
  that updates when someone posts finds three paths:
  - `--template live`: the wrong mechanism, a producer;
  - `--template board`: the right effect, written by hand (its view
    publishes the board to every stream);
  - `v.live`: the right effect, in one line.

  The word sat on the wrong one.
- **`producer` is the word the template's own docs use.** Its `Ticker` is
  a `Producer`, and SKILL.md says "work on a cadence is a `Producer`".
- **The method was unreleased; the template was not.** `v.live` merged
  after m0 0.15.0, and the template shipped in it. So the template keeps its
  old name for one release.

## What changed

- **The template moved.** `templates/live/` is `templates/producer/`, and
  `--template producer` writes it.
- **Its names moved too.** `LiveHandler` is `ProducerHandler`, `LiveState`
  is `ProducerState`, `live_urls` is `producer_urls`, `render_live` is
  `render_wave`, the fragment's id is `wave`, and the test is
  `test/test_producer.mojo`. Otherwise a generated application would still
  say "live" throughout.
- **`--template live` is still taken for one release.** `new.RENAMED`
  maps it to `producer`. `m0 new` then says on stderr that the name
  changed, and the help and usage don't list it. A later release removes
  it.
- **`board` is unchanged.** It still sends by hand from its view. Rewriting
  it on `v.live` would make it the one-line example, and that is a separate
  change.

## Not done

- Turbo 8 names the closest design "page refreshes" (`broadcasts_refreshes`
  on a model, a morph in the page). A literal name such as
  `v.refresh_on_write` was considered and not taken: it says the limit (a
  write by another program reaches no tab), but an agent is less likely to
  guess it. The docs state the limit instead.
