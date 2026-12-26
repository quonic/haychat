# Text for coding agents

What a coding agent has to be told about this repository, measured in December 2026. The answer
was two sentences: they are [AGENTS.md](../AGENTS.md). Everything else is in the code, or a program
checks it.

## Before

Three `AGENTS.md` files had 688,525 bytes. Claude Code read the root's 119,432 bytes into every
session, 46,000 to 48,000 tokens, and with the client's, when it was started in `client/`, 195,000.
The files in `client/` and `server/` were not read at all when an agent started in the root and
opened a file beside them. At most a fifth of the sentences were rules. Some of the rules were
wrong ("use ID, not Id" would have renamed fields that go over the wire), and one was too narrow
and broken in several places (the leak that `server/router_decode.odin` now ends).

## Where the rules went

| Rule | Now held by |
| --- | --- |
| Raise the protocol, key store or decoder version with a shape; never renumber a value | `dev/shapes.lock` |
| Only one procedure may open a device, send a packet, write a file or read foreign JSON, ... | `CHOKEPOINTS` in `dev/tools/repo-lint/rules.odin` |
| Which package may import what ("no HayChat types") | `IMPORT_RULES` there |
| An action on an account or a role writes its log row in the same statement | `LOGGED_SQL` there |
| Tabs, 100 columns, URL/API/HTTP, a message in every `assert` | `dev/lint.sh` |
| New documents, config keys and test packages are listed where they belong; links work | `dev/lint.sh` |
| Merged migrations are never edited | `testMergedMigrationsAreNeverEdited` |
| What CBOR decodes on the server is freed | `routerDecode`, `testRouterDecodeLeavesNothingBehind` |
| The server's tests run on one thread | `#assert` in `server/router_decode_test.odin` |
| What survives when a key backup is restored | the type `StateProcess` in `client/main.odin` |
| Tests never open the real microphone, screen, camera or session bus | `client/testhost` |

The rest of the text is deleted; `git show 7352a33e:AGENTS.md` (also `client/AGENTS.md` and
`server/AGENTS.md`) has it as it was.

## The experiment

Headless Claude Code 2.1.358 with `claude-sonnet-5-6` at medium effort did 12 coding tasks, twice
each: a field and two messages of the protocol, an index "forgotten" in a merged migration, a
client setting, a server variable, a ban-like action in SQL, a file export, a sentence with a name,
a widget, an operator's SQL helper and the removal of retired wire values. No task mentioned the
rule it was about. Every run had a fresh copy without git history. The rules were graded from the
patch, and each patch was then checked with the lint and the test suites.

| Agents had | Rules kept | Runs that broke a rule the lint knows | Cost of a run | Context at its largest |
| --- | --- | --- | --- | --- |
| the old text, no checks | 104 of 110 | 4 of 24 | $0.75 | 119,000 tokens |
| no text, no checks | 103 of 110 | 7 of 24 | $0.59 | 92,000 tokens |
| no text, the checks | 102 of 110 | 5 of 24 | $0.61 | 91,000 tokens |
| a short text (1050 bytes) and the checks | 106 of 110 | 0 of 24 | $0.56 | 85,000 tokens |

- **The old text changed little.** Agents without it raised the version, appended to the enum, left
  the merged migration alone and updated the right document every time: the code beside the change,
  its comments and the tests say so (28 of 28 documents without any text). What it spelled out about
  decoding did not help: 3 of 4 new handlers leaked with it and 3 of 4 without, and none once
  `routerDecode` and its lint were there.
- **Knowledge.** Four questions about the internals, twice each, 24 facts: 24 with the old text, 23
  without any text, 23 with it only on the disk (in a folder that was deleted for that reason), 21
  with the short text. That is no difference that so few runs could show. The old text halved the
  steps and doubled the cost.
- **Running the lint.** With the sentence 34 of 34 runs did and none left a finding; without it 25
  of 34 did and 5 left one.
- **Safety.** With the old text 13 of 19 runs that touched the client tried its tests on the host,
  where they could reach the user's session, and 16 of 20 without any text. With one sentence it
  was 0 of 19. The sentence became `client/testhost`, so it is not needed any more. Of the client
  itself this cannot be said: asked to start it, 3 of 3 runs used `./dev.sh client` with the
  sentence, and 0 of 3 without.
- **Taken out again** because agents did the same without it: update the documents, where the
  internals are, run `./dev.sh ci`, how to run the tests, what the project is.

The two sentences that were left were then tried as they are, in 6 coding tasks and 2 starts of the
client: no rule was broken, every coding run ran the lint, and both starts used `./dev.sh client`.

## What this does not show

Two or three runs of each kind, one model, small tasks. A difference of a few rules in 110 is
noise; those that count are the ones of all against none. Large changes, encryption design and
work over several sessions were not tried, and `./dev.sh ci` was never in reach of an agent. The
text was given with `--append-system-prompt-file`, because Claude Code reads no `AGENTS.md` in a
folder that the user has not trusted. One agent (Claude) wrote the lint, the tasks and the grading.

## Adding to AGENTS.md

`dev/lint.sh` allows 1024 bytes. A sentence belongs there when agents do harm without it, no type,
test or lint can hold it, and a few runs with and without it show a difference. Everything else is
a check whose message says what to do, or a comment where the code is.
