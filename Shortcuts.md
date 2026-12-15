# Shortcuts

Shared with every ProjectForge project and kept current by ProjectForge, so edits here are overwritten: change these in ProjectForge's meta doc. This project's own shortcuts are under SHORTCUTS in RamClean.md, and win on a clash.

When a message is a shortcut, or starts with one, do what it says.

- N,N,N (e.g. 3,3,3, or 5,0,2) — look at the project as it is now (the app, the code, the spec), then list N things to cut, N to add and N to improve, in that order; 0 skips a list. Rank each list by impact, give each item a line on why and what it rests on, and build nothing until I pick. If I say 3,3,3 - if some adjustments seem uncritical / excessive, mention it and modify the feedback list, otherwise, default should be doing all of it
- N/D,N/D,N/D (e.g. 3/5,3/7,3/10) — look at the project as it is now (the app, the code, the spec), then list N things to cut, N to add and N to improve, in that order; 0 skips a list. Rank each list by impact, give each item a line on why and what it rests on, and build nothing until I pick. If I say 3,3,3 - if some adjustments seem uncritical / excessive, mention it and modify the feedback list, otherwise, default should be doing all of it. D is on a score of 1-10 and is the level of depth / intensity of the respective cut / addition / improvement
- meta — followed by a rule: add it to META-INSTRUCTIONS in ProjectForge's meta doc (ProjectForge.md in ProjectForge's repo). Put it under the theme it belongs to, word it the way the doc is written, merge it into an existing instruction rather than repeating one, add a CHANGELOG line, show me the change, then commit.
- a1 c2 i3 — item codes alone, from your last N,N,N list (c cut, a add, i improve; a* means every add): build just those items, test them, then say what changed and how to check it.
- cp — commit everything in sensible commits and push; cpr also opens a pull request. Typing it is my go-ahead to push.
- rb — rebuild the app from this branch, install it, open it, and show me a screenshot that it launched.
- where — in three lines: what's running, what's done, and where the latest deliverable is (path or link), plus anything waiting on me.
