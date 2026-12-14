# Prompt log

The prompts that shaped RamClean, word for word, per session. Earlier sessions weren't logged here.

## 2026-11-20 — Clean up deadweight automatically

1. "RamClean: update this existing project. It's already built, so change what's here rather than starting it again. What I want changed, in my words: auto clean the non-running/deadweight projects periodically. How to go about it: Read RamClean.md and follow its META-INSTRUCTIONS, then the README and docs, and work the way the project already does. Edit what's here in place. Before rewriting a file wholesale or deleting anything, show me what would change and wait for my yes. Keep the README and docs in step with what changes, and add a CHANGELOG line if the project keeps one."
   → Two rounds of questions. Answers: clean both old project build folders and idle deadweight apps; "clean every 6 hrs or so so things dont get built up"; "every 6-12 hours. if it notices an overload ahead of time, it should do it automatically"; off by default with one switch in Settings; one notice with Undo; apps need deadweight + 2 h idle + no unsaved work; early runs on a disk forecast within 3 days, memory at 80% and memory pressure; 6 hours default. Trade-off named: freed memory vs. lost place. Led to `AutoClean.swift`, the Settings switch, the notification with Undo/Review, tests and docs.

## 2026-12-07 — Make the automatic clean far more proactive

1. "RamClean: update this existing project. It's already built, so change what's here rather than starting it again. What I want changed, in my words: become far more proactive - shorten the auto time period to kill of dead-weight. How to go about it: Read RamClean.md and follow its META-INSTRUCTIONS, then the README and docs, and work the way the project already does. Edit what's here in place. Before rewriting a file wholesale or deleting anything, show me what would change and wait for my yes. Keep the README and docs in step with what changes, and add a CHANGELOG line if the project keeps one."
   → One round of questions (automatic clean was off on this Mac; saved settings pinned the old values; regret rates from the 399 Quit/Keep answers by idle time). Answers: move saved values still at the old default and keep it opt-in; idle wait 1 hour; apps swept every 15 minutes, build folders every 6 hours. Led to `AutoCleanPolicy.appSweepMinutes`, the `appSweep` trigger, a "Quit apps idle for" picker, a one-time settings migration (`Preferences.revision`), cleans merging into one Undo bar, tests and docs.
2. "commit and push it, open a PR"
   → Committed, pushed and opened PR #9 after the no-attribution and `.claude/` checks.

## 2026-12-07 — Make RamClean itself lighter

1. "0, 0, 5"
   → The `N,N,N` shortcut: five things to improve.
2. "focus on optimization"
   → Measured RamClean itself: about 2.5% of a core all day, 107 MB, `habits.json` rewritten about every 30 s. A CPU sample put ~85% of its own work in one sort. Listed five optimizations, built nothing.
3. "Build 1–3"
   → Stats worked out once per app per check, power assertions read with `IOPMCopyAssertionsByProcess` instead of `pmset`, `habits.json` saved every 5 minutes plus on answers, quit and sleep. Tests, docs.
4. "commit and push it, open a PR"
   → Committed on its own branch stacked on PR #9, pushed, opened a PR.
5. "merge #9 then #10"
   → Merged #9, pointed #10 at main, merged #10. Measured the new build: 2.5% → 1.8% of a core (posted on #10), and a sample showed Create ML left 19 threads after training.
6. "Build 4 and 5"
   → Measured before building: linking Create ML costs ~0.8 MB; training leaves ~10 MB and 19 threads; three disk scans leave ~19 MB, ~13 MB of it returnable. One question (training in a helper and returning pages after scans, picked). Led to RamClean Trainer, the RamCleanTraining library, `MemoryFootprint`, native-only `build.sh` with `--universal`, release signing for the helper, tests and docs.

## 2026-12-14 — Even more efficient

1. "RamClean: update this existing project. … make this even more efficient. use the latest research on memory and cpu utilization … Commit 3 changed files … Keep the README and docs in step with what changes, and add a CHANGELOG line if the project keeps one."
   → Measured the running RamClean first: 133 MB after 7 days with only 51 MB in live allocations, ~2.9% of a core. Found the week-old helper-trainer work uncommitted in another worktree, and the 3 changed files in the main checkout (ProjectForge's new RamClean.md layout, rebuilt from a copy that predates the automatic clean). One batch of questions: build on the helper work (yes), target RamClean's own cost (yes), all four proposed changes, and merge the 3 files rather than commit them as they were. Benchmarks then showed the disk free-space query was ~22 ms of CPU per check, a third of sampling, so that became a fifth change in its own commit. Led to `CheckSchedule`, `ReliefSchedule`, `DiskFreeTracker`, path reuse in `ProcessSampler`, the memory-pressure handler, away mode, background-priority sampling, tests and docs. A fair A/B (both builds fresh, same warm-up) showed memory and threads down (71 → 63 MB, 12 → 6) but CPU about the same, since most of what's left with the window open is SwiftUI redrawing it.
