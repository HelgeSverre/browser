# Working on the Browser board

Follow [AGENTS.md](../AGENTS.md) in every worktree. The [project](https://github.com/users/HelgeSverre/projects/3) belongs to HelgeSverre. The issue destination is always HelgeSverre/browser.

## Check ownership

Review the active queue before claiming new work and again at handoff. Check that every active card has a current owner, a next step and evidence in the issue. Review queued work even if the original agent has stopped. Follow the [active work rules](../AGENTS.md#keep-active-work-moving).

```sh
gh project item-list 3 --owner HelgeSverre --limit 1000 --format json \
  --jq '.items[] | select(.status == "In progress" or .status == "In review") | [.content.number, .status, (.agent // "unclaimed"), .title] | @tsv'
gh run list --repo HelgeSverre/browser --branch main --limit 5
```

Use `gh issue view` and `gh project item-list` before starting. Substitute your issue number. Check the existing Agent value. If the issue belongs to someone else, coordinate scope before taking it.

```sh
issue=21
gh issue view "$issue" --repo HelgeSverre/browser
gh project item-list 3 --owner HelgeSverre --limit 1000 --format json \
  --jq ".items[] | select(.repository == \"https://github.com/HelgeSverre/browser\" and .content.number == $issue) | {id, status, agent, title}"
```

Create missing work using `gh issue create --repo HelgeSverre/browser` with an area label, milestone, scope and acceptance checks. Add the issue to the project if absent. Adding an existing issue returns its existing item.

```sh
item=$(gh project item-add 3 --owner HelgeSverre \
  --url "https://github.com/HelgeSverre/browser/issues/$issue" --format json --jq .id)
project=PVT_kwHOABCgdM4Bv79h
agentField=PVTF_lAHOABCgdM4Bv79hzht6oUY
statusField=PVTSSF_lAHOABCgdM4Bv79hzht6P6Y
```

## Using fewer API calls

For parallel work prefer the REST endpoint with `gh api`. It reads only the fields needed here and uses a separate limit from GraphQL. These IDs are specific to this board. Read once per transition and use the numeric item ID from the first column.

```sh
items=users/HelgeSverre/projectsV2/3/items
fields=460996518,461021510
gh api --paginate "$items?per_page=100&fields=$fields" \
  --jq '.[] | [.id, .content.number, (.fields[] | select(.name=="Status") | .value.name.raw), ([(.fields[] | select(.name=="Agent") | .value.raw)] | first // ""), .content.title] | @tsv'
```

For example, after setting `item` to that numeric ID and `owner` to the agreed role, claim the issue and verify both fields.

```sh
gh api --method PATCH "$items/$item" --input - --silent <<JSON
{"fields":[{"id":460996518,"value":"47fc9ee4"},{"id":461021510,"value":"$owner"}]}
JSON
gh api "$items/$item?fields=$fields" --jq '[.content.number, .fields]'
```

## Update and verify

Set a short role or branch name and an appropriate status. The example claims the Acid work. Substitute the real owner and status for your task. Read back the item after editing.

```sh
gh project item-edit --project-id "$project" --id "$item" --field-id "$agentField" --text acid
gh project item-edit --project-id "$project" --id "$item" --field-id "$statusField" --single-select-option-id 47fc9ee4
gh project item-list 3 --owner HelgeSverre --limit 1000 --format json \
  --jq ".items[] | select(.id == \"$item\") | {title,status,agent}"
```

| Status | Option ID | Use |
| --- | --- | --- |
| Backlog | `f75ad846` | Future work |
| Ready | `61e4505c` | Available for pickup |
| In progress | `47fc9ee4` | Active work |
| In review | `df73e18b` | Awaiting review or integration |
| Done | `98236657` | Closed and verified on main |

For a handoff, push the branch and open a pull request linked to the issue, then record the PR, scope, verification commands, results and open gaps in the issue. Use `gh project item-edit --project-id "$project" --id "$item" --field-id "$agentField" --clear` to release a claim when the issue goes back to Ready. Recheck status after pushes, issue closure and PR merges. GitHub may update the board automatically.

If field IDs change, refresh them using `gh project field-list 3 --owner HelgeSverre --format json`. If access fails, report the issue number, owner, intended transition and command error to the integrator.
