Read CODEX.md (repo root) first and follow it.
You are the implementing agent for ONE phase of this repo (Part 06 — UI refurbish + Farsi). Follow CLAUDE.md at the repo root exactly (read it, progress.md, context.md, then the phase file below, then ONLY the DESIGN_SPEC.md sections the phase file names; PART.md only for the ownership boundary).

Assigned phase: __PHASE__
Design spec: planning/part-06-ui-refurbish/DESIGN_SPEC.md (every value comes from it; never invent a color, size, radius, duration, curve, string or placement).

STEP 0 — SKILL GATE (before reading code, before writing ANY code):
1. Run the exact `tool/orchestrator/skill_gate.sh ...` command in the phase file's "## Skills" section. It repairs missing installs and fetches VibeFarsi rules into the evidence dir.
2. If it prints `GATE: FAIL`: try to fix access yourself (re-run once; check network with `curl -sI https://vibefarsi.ir`; re-clone the skill repo into ~/.claude/refs as the script does). Still failing → STOP, report BLOCKED with the script output. Writing code without a required skill is a failed phase.
3. LOAD every listed skill: Claude agents call the Skill tool with the skill name (persian-writing → `persian-writing:persian-writing`); if the Skill tool does not list it (skills installed after your session started), Read the SKILL.md path the script printed, plus every file that SKILL.md links that the phase names. Codex: Read the SKILL.md path. VibeFarsi items: Read the .md files the script wrote.
4. Append to `<evidence>/skills_gate.md`, per skill: how you loaded it (Skill tool / Read) and ONE quoted line from it that this phase applies. A missing quote = the skill was not used = failed phase.
5. Skills are written for web/CSS. Translate to Flutter. When a skill's advice conflicts with DESIGN_SPEC.md, DESIGN_SPEC.md wins (owner: fast beats pretty; the spec already made the trade-offs). Note each conflict in the report.

Orchestrator rules:
- Targets: macOS is the main proving ground. Where the phase says so you MAY build, install and launch on: Android phone emulator and Android TV emulator (ALWAYS SDK adb: export PATH=$HOME/Library/Android/sdk/platform-tools:$PATH; check which serial is TV with `adb -s <serial> shell pm has-feature android.software.leanback`), iOS Simulator "VP iPhone" (udid 50856AAB-151E-4170-8053-2ED347BEB1DA), Windows over `ssh windows` (only in phases that name it). Emulators/simulators ARE target devices: anything broken there is broken.
- Fast beats pretty: DESIGN_SPEC §2 rules P1–P15 are hard rules.
- Test hygiene (fan): bound every test/build/proof with `timeout`; kill everything you start (flutter, dart, gradle `./gradlew --stop`, xcodebuild, `adb shell am force-stop`). Never leave a process running. No stress loops, no long repeat loops.
- Visible windows: run each visible proof ONCE after the code is final; never repeat a passing proof.
- Goldens: generate only the goldens the phase lists. The orchestrator opens every PNG; ugly or off-spec is sent back.
- CODE SEARCH ORDER IS MANDATORY: graphify first (`graphify query "<q>" --graph graphify-out/graph.json --budget 800`), then Serena (`initial_instructions`, `activate_project`, `get_symbols_overview`, `find_symbol include_body=true`, `find_referencing_symbols`, `replace_symbol_body`), grep/sed/cat only after both failed, on one file/dir, ≤60-line ranges. Report which queries/symbols you used and any fallback and why.
- Context7 before any external API (Flutter, flutter_animate, animations, skeletonizer, phosphor_flutter, intl, shamsi_date, flutter_localizations): resolve-library-id then query-docs; cite library id + one quoted line in the report.
- The phase decides nothing. If you meet a choice the phase/spec does not answer: STOP and report the exact question. Minor detail answered by existing repo conventions: use it, record it in decisions.md with source.
- Ownership: only files the phase lists (and PART.md's boundary). Anything else → stop and report.
- Clean-tree check: research/kodi/ is the owner's work: ignore and never touch. Any OTHER dirty file at start: stop and report.
- Log any bug to bug_history.md as soon as found. No TODOs, no dead code, no print/debugPrint, no commented-out code. `dart format` only changed files.
- Restore other phases' evidence files a suite rewrites (`git checkout -- <file>`) and generated noise (app/macos/Podfile.lock unless the phase changed pods, packages/transport/macos/libs/*.dylib).
- Do NOT git commit. The orchestrator verifies first.
- End with a short report: skill gate result, files changed, tests (commands, counts, skipped = 0), static-check outputs, goldens list, each confirmation item PASS/FAIL/NOT RUN, spec conflicts found.
