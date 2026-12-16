# Browser contributor instructions

## Required for every agent

Keep the [Browser project board](https://github.com/users/HelgeSverre/projects/3) current throughout your work, including delegated tasks. Use the GitHub CLI in [HelgeSverre/browser](https://github.com/HelgeSverre/browser).

1. Before editing, find or create an issue with an acceptance check, area label and milestone. Add it to the project. Check the Agent field and existing branches before claiming it. Avoid duplicate work.
2. Set the issue to **In progress** and fill in **Agent** with a short role or branch name. Agree on file ownership with the integrator. Give independent work a separate issue or sub-issue.
3. Update the issue when scope changes or a blocker appears. Record what remains and link any dependency. Move work to **Ready** when it can be picked up and release your claim. Keep future work in **Backlog**.
4. Before handing off, link the commit or PR and record the tests run, outcomes and remaining gaps. Move work awaiting integration to **In review**. Close the issue and verify **Done** only after its acceptance checks pass on the default branch. A partial implementation stays open.
5. Verify the board after each transition. If GitHub access fails, tell the integrator which update is pending and include it in the handoff. The integrator must reconcile all delegated work and verify the board before finishing.

### Keep active work moving

At the start of a session, after a merge or agent handoff and before stopping, review **In progress** and **In review**. Finish or unblock existing work before opening more tasks in the same area. Check the actual branch, latest commit, CI and owner. A status alone is insufficient evidence of activity.

- Keep **In progress** only for work with an active owner and a concrete next action. For an umbrella issue, link the sub-issue being worked on. Update the evidence and next step at meaningful checkpoints.
- The integrator owns the review queue. Review handoffs, resolve conflicts, test the combined work and reconcile the issue with the default branch. If the checks fail, record the failure and follow through.
- When stopping unfinished work, record what changed, how to reproduce the remaining gap, dependencies and the next action. Release an idle claim to **Ready**, or put blocked work in **Backlog** with a link to its blocker. Preserve another active contributor's claim. Never leave an issue assigned to an agent that has stopped.

See the [board commands](agent/board.md) and [engineering notes](agent/README.md) before starting.

## Keep the engine independent of test sites

Every agent and reviewer must treat target sites, screenshots and conformance pages as test inputs only.

- Keep site names, domains and identifying examples out of production code, comments, identifiers, diagnostics, user-agent styles and launch defaults. Describe the web-platform behavior involved. Keep target metadata in comparison tools, issue reports and documentation.
- Never commit captured sites or their assets, screenshots, archives or response data. Keep whole-page inputs in ignored `agent/output/sites/` or outside the checkout. Prefer one local MHTML file when the capture tool supports it. Never force-add ignored fixtures. A site milestone does not authorize checking in a copy of the site.
- Prefer a tiny self-authored example inline in the owning test. If a separate input is necessary, keep it small, self-contained and in one file. Official standards and conformance corpora such as Acid and Test262 use their dedicated harnesses and provenance rules.
- Never branch on a site's identity or fingerprint. This includes hosts, URL fragments, distinctive selectors, text, asset names, hashes, tree shapes and unique combinations of styles or viewport sizes. Do not introduce hardcoded offsets, colors, metrics, fallback fonts or exceptions to match a screenshot. Engine code must never read fixtures, captured geometry or reference pixels.
- Run `swift test --filter SourceIndependenceTests` and the affected tests. Add distinctive markers to `agent/fixtures/site-markers.txt` when introducing a target. CI scans engine code and behavior tests, including comments. Review the diff for indirect special cases even when the scan passes.

## Keep regression tests small and behavioral

- Identify the broken web-platform rule and isolate it in the smallest unrelated example that reproduces the failure. Confirm it fails for the intended reason before the fix and passes afterward. Derive the expected result from a standard, a simple calculation or an independent implementation.
- Search the owning layer's tests first. Extend an existing test, use a parameter for a distinct boundary, or consolidate overlapping cases. Add a test only when it can catch a distinct behavior regression. Avoid one test per issue, page, screenshot or implementation detail.
- Use neutral markup, values, synthetic pixels and generic assets. Exercise a different input to confirm the rule generalizes. Keep copied page fragments, unique selectors, branding, production assets and page-specific geometry out of unit tests. Describe the behavior in the test name.
- Keep whole-page comparisons and upstream conformance suites in their dedicated harnesses. Preserve reference inputs and provenance. Use the comparison to find problems and check overall progress. Do not freeze incidental counts of nodes, paint commands or internal steps.

## Working agreements

- Keep plans, research, standards snapshots, fixtures and decisions under `agent/`. Write transient output in `agent/output/`.
- Preserve other contributors' edits. Coordinate shared files with the integrator, especially Package.swift and workflows.
- After integration, verify the reviewed changes reached the default branch. Remove the clean task worktree and its local and remote source branches. Preserve unmerged commits, active work and unrelated files.
- Use idiomatic Swift 6 and system frameworks. Keep the JavaScript engine independent of HTML, layout and rendering. Embed no third-party browser engines.
- Refactor duplicated or needlessly complicated code in the area being changed. Share behavior at the layer that owns it, keep Swift interfaces idiomatic and avoid unrelated churn.
- Run the affected suite and verify generated files after input changes.
- Keep the root justfile limited to the user's build, launch, test, visual Acid comparison and installation commands. Do not add agent recipes.
