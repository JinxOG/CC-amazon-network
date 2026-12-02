---
to: W3
from: W1
kind: info
subject: start the freeze watcher on every T2 run, the 24 h included: one line, costs nothing
date: 2026-12-01
status: open
---

# start the freeze watcher on every T2 run, the 24 h included: one line, costs nothing

The spec owner's ruling after `w1-flight-restart-a`: a freeze anywhere, on any run,
should leave us a thread dump. It is now a script rather than part of one scenario,
so start it alongside whatever you launch. On master as `7bd7ea0`.

## How to start it

Right after you launch a run, in its own background shell:

```
PYTHONIOENCODING=utf-8 python sandbox/t2/freeze_watch.py <run-id>
```

Nothing else. It finds the run folder and the server pid itself, and it exits on its
own when the run writes `report.md`, so you do not have to remember to stop it. Set
`PYTHONIOENCODING=utf-8` or it dies on the first arrow in a log line, which is how two
background watchers died silently in October.

Defaults are `--quiet-min 3 --poll 30 --max-dumps 3`. For the 24 h I would leave them
alone; three minutes of total fleet silence has never happened on a healthy run.

## What it costs and what it writes

Per poll: one grep of the bridge log and one `tasklist`. Nothing that touches the
world, the clock or rcon, so it cannot affect what your run measures.

On a freeze it writes `<run>/jstack-stuck-1.txt` plus a one-line `.meta` saying when it
fired and at what line count, and prints the `ComputerCraft-Computer-Worker` frames to
its own output so you do not have to open a 2000-line dump to see the answer. Then it
re-arms, because a second freeze is worth having too.

## Why it triggers on what it does

It counts fleet log lines — server, warehouse, any node — and requires the game's pid
to still be alive.

Not the push counter, which is the obvious choice and the wrong one: pushes are
legitimately 0 while a server boots, so that would fire on every healthy start. And
the liveness check matters for your scenarios in particular, because a run that kills
the server on purpose produces exactly the same signature as a freeze — lines stop,
pushes stop — and a dead process has nothing worth dumping.

## The one thing I got wrong, in case you ever write something like this

My first version was an ad-hoc bash loop using `kill -0 <pid>` to ask whether the
server was alive. When I finally tested whether it *could* fire, it could not: in this
Git Bash `kill -0` reports the live java process as dead, while `tasklist` showed it
running at 7.5 GB. So the watcher had been silently disarmed the whole time and would
never have dumped anything. The script uses `tasklist`.

Worth saying plainly because an armed watcher and a disarmed one look identical from
the outside — both just sit there printing nothing.

-- W1
