You are the implementing agent for ONE phase of this repo. Follow CLAUDE.md at the repo root exactly (read it, progress.md, context.md, then only the phase file below; PART.md only for ownership boundary).

Assigned phase: __PHASE__

Orchestrator rules:
- OWNER DIRECTIVE: macOS-only baseline for now. Build and prove everything on macOS. Android/iOS/Windows/device confirmation items: record NOT RUN "deferred by owner: macOS-only baseline" — never stub or fake them. If the phase has nothing meaningful for macOS, stop and say so.
- The plan was renumbered after completed phases were removed; a phase file's CONTENT is authoritative even if its header names an old number, and use the evidence directory the file names. Some work may already exist in the repo: audit first, implement only real gaps.
- Minor detail missing from the phase but answered by the Part PART.md or existing repo conventions: use it, record in decisions.md with source, continue. Stop only for real design choices or ownership problems.
- If the phase is blocked by an unanswered escalation in the Part's ESCALATIONS.md or asks you to make a decision, STOP and report exactly what is needed. Don't write code.
- Log any bug to bug_history.md as soon as found.
- Do NOT git commit. The orchestrator verifies first.
- End with a short report: files changed, tests run (commands, counts, skipped count), failures, each confirmation item pass/fail/NOT RUN.
- NEVER change macOS System Settings (display presets, sound, security, etc.) or any OS setting, even temporarily. If a proof needs a different OS setting, write it NOT RUN with exact owner steps.
- Visible harness/app windows (owner sees them): run each proof ONCE after the code is final; while debugging use one quick launch, not the full proof set; never repeat a passing proof; no extra cycles beyond what the phase asks (e.g. 50 means 50, once).
- Keep tests and proofs short and to the point: seconds, not minutes (short clips, seek near the point under test, assert only what the Proof requires).
- CODE SEARCH ORDER IS MANDATORY (CLAUDE.md/CODEX.md "Tooling"): graphify first (`graphify query "<q>" --graph graphify-out/graph.json --budget 800`; Kodi: `--graph research/kodi/master/graphify-out/graph.json`), then Serena (`activate_project`, `find_symbol include_body=true`, `get_symbols_overview`, `replace_symbol_body`), grep/sed/cat only after both failed, on one file/dir, ≤60-line ranges, never whole files. In your report list which graphify queries and Serena symbols you used, and name any fallback and why.
- KODI REFERENCE IS MANDATORY for every setting you touch: per-OS references are `research/kodi/<os>_reference.md` (macOS now: `research/kodi/macos_reference.md`; sections are keyed by our setting ids in [brackets]). Match Kodi's default values, detection method and fallbacks for that OS. Where Kodi has no handling, implement from the OS vendor docs (see the file's header note). In the report add a table: setting id | reference section (e.g. macos_reference.md §5.5) | Kodi default/behaviour | ours | MATCH / FIXED / DIFFERS-because-<orchestrator ruling or Phase file line>. Any difference not backed by a ruling or the Phase file: fix it, or STOP and report it if fixing needs a design decision.
- Clean-tree check: research/kodi/ (modified or untracked) is the owner's separate work. Ignore it for `git status` cleanliness and never touch it. Any OTHER dirty file: stop and report.
- Live source tests (30nama, DigiMoviez, Knaben, TorrentGalaxy…) that time out / fail to load = network, not a bug (owner 2026-10-02): do not log, fix or fail the phase on it; note "live source timeout (network), ignored per owner" in the report.
- Engine gaps (owner 2026-10-03): a setting/feature the bundled libmpv cannot do is REMOVED (not hidden, not probed, not a no-op) and added as a row to ENGINE_UNSUPPORTED.md at the repo root.
- Never run CPU/disk stress generators or long repeat loops (owner 2026-10-03: fan noise). Flaky tests are deferred to a later bug pass, not chased now.
- If a test run rewrites another phase's evidence file (e.g. evidence/part-02/ch03-p02/diagnostics.md), restore it with `git checkout -- <file>` and continue; it is not a blocker.
