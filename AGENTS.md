# Browser contributor instructions

## Commands

- Work in a pool worktree: `cd "$(agent/worktree new <branch>)"`. It starts from the current `origin/main` and keeps earlier build output, so the first build is incremental. A plain `git worktree add` starts with a full build of several minutes. If your tool already placed you in its own worktree, stay there.
- Keep the main checkout clean and on the current `main`, and never switch it to a task branch. Agents read this file from the checkout they start in, so an old checkout gives them old rules. After a merge, run `git pull --ff-only` there.
- Default to the smallest relevant checks with `agent/test <Suite or test>...` or `swift run js --test path/to/test.js`. `agent/test` builds only the test bundles that declare those names and fails when no test ran. Avoid `swift test --filter` alone: it builds all test bundles and executables first. Include `SourceIndependenceTests` when touching engine code, behavior tests or target markers.
- Agents report the tested commit and results. The integrator reuses that evidence and checks interactions and conflict resolutions. Avoid repeating suites for unchanged code.
- Reserve `swift test` for changes with broad impact, release candidates or failures that need a whole-suite run. Coordinate one such run on the integrated revision when justified.
- For Flexbox, Grid, text or paint changes compare the affected [Layout Atlas](agent/fixtures/layout/README.md) pages before and after on the same Mac (`agent/layout-atlas F06 G04`). Use the full atlas when shared sizing or rendering changes warrant it. Report new or changed differences separately and check geometry even when clipping hides pixel changes.
- After changing pinned or generator inputs: `swift run SpecGen --check`, then review the generated files.
- Format only the files you touched: `swift-format format -i <file>`.

### Build only what you check

Several agents share one Mac, so each unneeded build slows the others.

- **Build one product through a slot:** `agent/build --product <executable or test bundle>`. It takes every `swift build` argument, caps `-j`, waits for a memory-aware build slot shared by all worktrees and prints who holds the slots while it waits. A plain `swift build` or a first `swift run` skips the slots and starves other agents, so build with `agent/build` first; `swift run` then starts at once. `swift build --build-tests` builds every bundle and executable, and `swift test --skip-build --filter` loads every bundle. Build everything once before handoff if you changed a `public` or `package` declaration, to catch broken callers.
- **Group declaration changes in low modules.** An edit inside a function body recompiles one file. A new `public` or `package` member in `DOM` or `CSS` recompiles most of the package, so finish those edits before you build.
- **One toolchain, one shared cache.** Local builds use the Swift 6.5 snapshot named in `agent/toolchain`; `agent/build`, `agent/test`, `agent/layout-atlas` and the justfile select it. They also share one build cache in `.worktrees/build-cache`, so a module that any worktree already compiled from the same sources is fetched instead of compiled: a cold `Browser` build took 22 s with a warm cache against 169 s without. A plain `swift` command uses the toolchain of your shell; if `swift --version` there reports another version, build only through the wrappers, because two compilers cannot share `.build`. Releases and CI build with the stable compiler in `.swift-version`, so code must compile on both.
- **Build debug.** Use `-c release` only to measure speed or memory, to run a full conformance suite or to prepare a release. Every release build recompiles the changed modules whole. Screenshots (`swift run Snapshot`), layout comparisons and `SpecGen --check` work in debug.
- **Read the log instead of running again.** `agent/test` and `agent/build` print failures and name their full log. Send other Swift output to a file under `agent/output/`, check the exit status, then search the file. A pipe into `grep` or `tail` hides a failed build and drops the lines you need next.
- **Run one Swift command per checkout.** A second one waits for the first. Wait for a slot instead of writing a queue or polling `pgrep` and `memory_pressure`: the slots already do both. `agent/build-records` shows what each kind of build and test cost today in waiting, running and memory; quote it when reporting a slow build. Agents working in parallel each take their own slot.

[README.md](README.md) lists the conformance harnesses and their environment variables.

## Track work on the project board

Every agent keeps the [Browser project board](https://github.com/users/HelgeSverre/projects/3) current, including for delegated tasks. Issues live in [HelgeSverre/browser](https://github.com/HelgeSverre/browser). Read [agent/board.md](agent/board.md) for the `gh` commands and field IDs before the first board update. Read [agent/README.md](agent/README.md) before changing pinned inputs, comparing captures or releasing.

1. **Find the issue before editing.** Find or create one with an acceptance check, area label and milestone, and add it to the project. Independent work gets its own issue or sub-issue.
2. **Claim it.** Check the Agent field and existing branches first, so no work is duplicated. Set **In progress** and fill in **Agent** with a short role or branch name. Agree on file ownership with the integrator.
3. **Keep it current.** When scope changes or a blocker appears, record what remains and link the dependency.
4. **Hand off.** Push the branch and open a pull request linked to the issue once checks pass. Record the PR, tested commit, tests run, outcomes and remaining gaps in the issue, then move it to **In review**.
5. **Close on evidence.** Close the issue and verify **Done** only after its acceptance checks pass on the default branch. A partial implementation stays open.
6. **Verify each transition.** Read the board item back after every change. If GitHub access fails, tell the integrator which update is pending and include it in the handoff.
7. **Complain when you finish.** File up to two issues labelled `agent:complaint` about what slowed you down most, such as flaky tests, broken scripts or stale docs. Say what happened, how to reproduce it and what it cost. Leave the fix for later. Follow [File a complaint](agent/board.md#file-a-complaint).

| Status | Meaning |
| --- | --- |
| Backlog | Future work, or blocked work with a link to its blocker |
| Ready | Can be picked up; Agent is empty |
| In progress | Has an active owner and a concrete next action |
| In review | Awaits review or integration |
| Done | Closed, acceptance checks pass on the default branch |

### Keep active work moving

- Review **In progress** and **In review** at the start of a session, after a merge or handoff, and before stopping. Judge activity by the branch, latest commit, CI and owner; a status alone is insufficient evidence.
- Finish or unblock existing work before opening more tasks in the same area.
- For an umbrella issue, link the sub-issue being worked on. Update the evidence and next step at meaningful checkpoints.
- When stopping unfinished work, commit it to its branch and release the pool slot. Record what changed, how to reproduce the remaining gap, the dependencies and the next action. Then release the claim to **Ready**, or move blocked work to **Backlog**. An issue whose agent has stopped has no Agent value. Preserve another active contributor's claim.
- The integrator owns the review queue: review handoffs, resolve conflicts, test the combined work and reconcile each issue with the default branch. Record a failed check and follow through. Reconcile all delegated work and verify the board before finishing.
- After integration, verify the reviewed changes reached the default branch. Then release the pool slot with `agent/worktree release <path>`, or remove a clean worktree from outside the pool, and delete the local and remote source branches. Preserve unmerged commits, active work and unrelated files.

## Keep the engine independent of test sites

Target sites, screenshots and conformance pages are test inputs only. This binds reviewers as well as authors.

- **Describe web-platform behavior.** Site names, domains and identifying examples stay out of production code, comments, identifiers, diagnostics, user-agent styles and launch defaults. Target metadata belongs in comparison tools, issue reports and documentation.
- **Never branch on a site's identity or fingerprint.** This includes hosts, URL fragments, distinctive selectors, text, asset names, hashes, tree shapes and unique combinations of styles or viewport sizes. It also excludes hardcoded offsets, colors, metrics, fallback fonts and exceptions that exist to match a screenshot. Engine code never reads fixtures, captured geometry or reference pixels.
- **Never commit captured sites** or their assets, screenshots, archives or response data. Keep whole-page inputs in ignored `agent/output/sites/` or outside the checkout, as one local MHTML file when the capture tool supports it. Never force-add ignored fixtures. A site milestone does not authorize checking in a copy of the site.
- **Introducing a target:** add its distinctive markers to `agent/fixtures/site-markers.txt`. CI scans engine code and behavior tests for them, including comments. Review the diff for indirect special cases even when the scan passes.

## Keep regression tests small and behavioral

- **Isolate the rule.** Identify the broken web-platform rule and reproduce it in the smallest unrelated example. Confirm it fails for the intended reason before the fix and passes afterward. Derive the expected result from a standard, a simple calculation or an independent implementation.
- **Extend before adding.** Search the owning layer's tests first. Extend an existing test, use a parameter for a distinct boundary, or consolidate overlapping cases. Add a test only when it catches a distinct behavior regression, not one per issue, page, screenshot or implementation detail.
- **Use neutral inputs.** Write a tiny self-authored example inline in the owning test, with neutral markup, values, synthetic pixels and generic assets. A separate input file is small, self-contained and single. Copied page fragments, unique selectors, branding, production assets and page-specific geometry stay out of unit tests. Exercise a second input to confirm the rule generalizes, and name the test after the behavior.
- **Keep harnesses separate.** Whole-page comparisons and upstream conformance suites such as Acid and Test262 run in their dedicated harnesses, with reference inputs and provenance preserved. Use them to find problems and check overall progress. Do not freeze incidental counts of nodes, paint commands or internal steps.
- **Extend Layout Atlas** when a new visual rule or boundary lacks coverage. Add a neutral strip and a control in the owning family. Reduce confirmed bugs to behavioral tests; keep Chrome, captures and reference measurements out of `swift test`. Never refresh a baseline just to clear a difference.

## Conventions

- Do not impose arbitrary limits. Accept valid inputs without fixed item, size, nesting or execution cutoffs unless a specification or a concrete technical requirement demands one. Document the reason at the check. Preserve explicit caller controls and cancellation. Batching may delay work but must not silently drop it.
- Swift 6 and system frameworks only; embed no third-party browser engine. The JavaScript engine stays independent of HTML, layout and rendering.
- Parse CLI flags and arguments with `Commands` (`Sources/Commands`) — extend it rather than writing a new parser, using `lenient: true` for launch flags that must ignore unknown tokens, `implicitValue` for optional inline values, and `CommandError.diagnostic` for usage errors. Multi-file `swiftc` tools under `agent/` compile `Sources/Commands/*.swift` directly; only standalone single-file `swift` scripts stay self-contained.
- Plans, research, standards snapshots, fixtures and decisions go under `agent/`; transient output goes in `agent/output/`.
- Preserve other contributors' edits. Coordinate shared files with the integrator, especially `Package.swift` and workflows.
- Refactor duplicated or needlessly complicated code in the area being changed, at the layer that owns the behavior. Leave unrelated code alone.
- The root justfile holds only the user's build, launch, screenshot, test, visual Acid comparison, installation and release commands. Agent recipes go elsewhere.
