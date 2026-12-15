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

- Keep site names, domains and identifying examples out of production code, comments, identifiers, diagnostics, user-agent styles and launch defaults. Describe the web-platform behavior involved. Site-specific material belongs in test fixtures, comparison tools, issue reports and documentation.
- Never branch on a site's identity or fingerprint. This includes hosts, URL fragments, distinctive selectors, text, asset names, hashes, tree shapes and unique combinations of styles or viewport sizes. Do not introduce hardcoded offsets, colors, metrics, fallback fonts or exceptions to match a screenshot. Engine code must never read fixtures, captured geometry or reference pixels.
- Reduce each discrepancy to a neutral example. Identify the relevant standard or interoperable behavior and add a focused regression test in the owning layer. Vary content, identifiers, dimensions or other inputs to show that the rule generalizes. Check an unrelated case for regressions. Keep the original reference intact.
- Run `swift test --filter SourceIndependenceTests` and the affected tests. Add distinctive markers to `agent/fixtures/site-markers.txt` when introducing a target. The normal CI suite scans production files, including comments. Review the diff for indirect special cases even when the scan passes. Reject fixes that only work on a target page.

## Working agreements

- Keep plans, research, standards snapshots, fixtures and decisions under `agent/`. Write transient output in `agent/output/`.
- Preserve other contributors' edits. Coordinate shared files with the integrator, especially Package.swift and workflows.
- Use idiomatic Swift 6 and system frameworks. Keep the JavaScript engine independent of HTML, layout and rendering. Embed no third-party browser engines.
- Add focused tests and run the affected suite. Verify generated files after input changes.
- Keep the root justfile limited to the user's build, launch, test, visual Acid comparison and installation commands. Do not add agent recipes.
