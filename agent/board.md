# Working on the Browser board

Follow [AGENTS.md](../AGENTS.md) in every worktree. The [project](https://github.com/users/HelgeSverre/projects/3) belongs to HelgeSverre. The issue destination is always HelgeSverre/browser.

## Set up the calls

Use the REST endpoint with `gh api`. `gh project` commands and `gh issue create` with a project use GraphQL, whose hourly quota all agents on this account share and sometimes use up. REST has its own quota, and its `q` filter finds a card in one call.

These IDs belong to this board. Define them once per shell; the examples below use them.

```sh
items=users/HelgeSverre/projectsV2/3/items
fields=460996518,461021510 # Status, Agent
row='.[] | [.id, .content.number, (.fields[] | select(.name=="Status") | .value.name.raw), ([(.fields[] | select(.name=="Agent") | .value.raw)] | first // ""), .content.title] | @tsv'
```

Each line that `row` prints has the item ID, issue number, status, agent and title.

## Check ownership

Review the active queue before claiming new work and again at handoff. Check that every active card has a current owner, a next step and evidence in the issue. Review queued work even if the original agent has stopped. Follow the [active work rules](../AGENTS.md#keep-active-work-moving).

```sh
gh api -X GET "$items" -f per_page=100 -f fields=$fields -f q='status:"In progress","In review"' --paginate --jq "$row"
gh run list --repo HelgeSverre/browser --branch main --limit 5
```

Read the issue and its card before starting. Substitute your issue number. Check the existing Agent value. If the issue belongs to someone else, coordinate scope before taking it.

```sh
issue=21
gh api "repos/HelgeSverre/browser/issues/$issue" --jq '.title, .state, .body'
gh api -X GET "$items" -f fields=$fields -f q="$issue" --jq "$row"
```

`q` also matches text, so check that the number in the second column is your issue. A card added moments ago may not be found yet; read it by its item ID, as below.

## Create an issue

Give missing work an area label, milestone, scope and acceptance checks. Adding an issue to the board returns its item. If the issue is already there, the call fails with "Content already exists"; find its item with the `q` call above.

```sh
gh api repos/HelgeSverre/browser/issues -f title='…' -F body=@body.md -f 'labels[]=area:js' -F milestone=2 --jq .number
issue=21 # the number it printed
id=$(gh api "repos/HelgeSverre/browser/issues/$issue" --jq .id)
item=$(gh api -X POST "$items" -f type=Issue -F id="$id" --jq '.id // .value.id')
```

`gh api repos/HelgeSverre/browser/milestones --jq '.[] | [.number, .title] | @tsv'` lists the milestone numbers.

## Update and verify

Set `item` to the item ID, `owner` to a short role or branch name and `status` to an option ID from the table. Read the card back after every change.

```sh
item=<item ID> owner=acid status=47fc9ee4
gh api --method PATCH "$items/$item" --input - --silent <<JSON
{"fields":[{"id":460996518,"value":"$status"},{"id":461021510,"value":"$owner"}]}
JSON
gh api "$items/$item?fields=$fields" --jq "[.] | $row"
```

To release a claim when the issue goes back to Ready, send `{"id":461021510,"value":null}` for the Agent field.

| Status | Option ID | Use |
| --- | --- | --- |
| Backlog | `f75ad846` | Future work |
| Ready | `61e4505c` | Available for pickup |
| In progress | `47fc9ee4` | Active work |
| In review | `df73e18b` | Awaiting review or integration |
| Done | `98236657` | Closed and verified on main |

For a handoff, push the branch and open a pull request linked to the issue, then record the PR, scope, verification commands, results and open gaps in the issue. Recheck status after pushes, issue closure and PR merges. GitHub may update the board automatically.

If field IDs change, refresh them using `gh api users/HelgeSverre/projectsV2/3/fields`. If access fails, report the issue number, owner, intended transition and command error to the integrator.
