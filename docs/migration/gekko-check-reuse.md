# gekko-check-reuse: a reused pass has equal inputs

Base commit: 35831015. Changes `scripts/check_runner.py`, its configuration, tests and documentation. No product code changes.

**The rule.** A reused pass implies that every input that can change its verdict is recorded and equal. Absence and folder contents are inputs. A task whose inputs cannot be bounded is never reused.

## Points for the operator and the reviewer

1. **The gate refuses this slice as it is configured.** `gate.py` reports "no production Odin change" unless the slice file has `"maintenance": true`. `slices/gekko-check-reuse.json` lacks it; `gekko-check-runner.json` has it. The brief forbids product changes, so the operator must add the flag. Do not add an Odin edit to get past the gate.
2. **The outside policy was tried on real tasks.** A scratch profile refused all reads and program starts outside the checkout except the list in "Outside the checkout", with the Git and listing rules as corrected after the review. `test:shapes`, `test:ui`, `test:pasteboard`, `test:layout`, `verify:packages`, `verify:nested-svg` and `verify:safety` passed under it. The checkout itself was open, as for a whole-tree task. Not tried: the other tasks, and the rule that hides retained output.

   **Correction after gate attempt 1.** That trial was too weak: it could not show refusals inside the checkout or in retained output. Under the production profile 12 of 16 windowless tasks failed. Three grants were missing: metadata of child folders, the private `mise` state, and Raven's `audit` scratch folder. They are now in "Checkout reads", "Environment" and "Configuration". The fixture tests did not show this, so every reusable task has to pass once under its real profile.
3. **The model is written and checked.** `reuse.qnt` is in the notes folder of this slice. `safe` holds over 146,476 states (Veil, 36 s at load 32), and all six refutations were found.
4. **Not measured: the time of a whole unchanged run.** The machine had a load of 32. Planning alone took 118 s of wall time and about 56 s of CPU. The implementer measures before and after.

5. **Two folder listings stay open and are not recorded:** the parents of the checkout and `$raven`. Odin and Raven need them; see "Listings". Only names are visible, never contents. The reviewer should judge this exception.

### Result of the design review

All three findings are correct and repaired.

| Finding | What I found | Repair |
|---|---|---|
| 1. `file-read*` on parent folders allows listing them | Confirmed with `sandbox-exec`. The proposed correction alone is not enough: with every listing refused, `verify:packages`, `test:layout` and `verify:nested-svg` fail | "Listings", step 10 |
| 2. "The folder of this worktree" is all of `.git` in a main clone | Confirmed: `git rev-parse other` and `git reflog` worked under the old rule. The submodules' Git folders and the common `HEAD` had the same fault | "Git" |
| 3. The shortcut in `recheck` misses inputs | Confirmed: `Tree` holds only files that Git lists, and products are not in the key | "Check before success"; the shortcut is gone |

Both non-blocking notes are adopted: the interpreter of the fixtures ("Existing tests"), and the names left out of `ignored-names`.

## Verified current gap

All lines are in `scripts/check_runner.py` at the base commit. "Run" means that a researcher reproduced it (`fable-b.md` H1 to H9, `astra-b.md` B5) and I confirmed the cause in the code.

| # | Input that changes unnoticed | Cause | Evidence |
|---|---|---|---|
| G1 | New file, new or empty folder in a folder the task may list | `Tree` (183) knows only files from `git ls-files`. The key gets `names:` only for folders that are not wholly covered (581-584), but the profile allows wholly covered folders as a subtree (`listable`, 637) | run |
| G2 | Declared path that was absent | `scan_task` (407) drops a missing `reads` entry without a trace | run |
| G3 | Ignored file that appears | It is not in `Tree`. A whole-tree task has no profile (`start`, 1163), so it can read it | run |
| G4 | Target of a link that leaves the checkout | `Digests.of` stores the text of the link; the scan skips links (372) | run |
| G5 | File written by a dependency that is not a producer | Only producers and `$out/NAME` pairs enter the key (`inferred`, 1004; `decide`, 1014) | run |
| G6 | `HOME`, `USER`, `LOGNAME`, `MISE_TRUSTED_CONFIG_PATHS` | Passed to the task (508) and left out of the key (588) | run for `USER` |
| G7 | Tool replaced in place | Tools are keyed by version and path; only `odin` has a digest (535-537) | run |
| G8 | Git state read by a program whose call the scan does not see | `.git` is always readable (726) and keyed only if a pattern finds the word (`shell_git`, `python`) | run |
| G9 | Files outside the checkout | The profile starts with `(allow default)` and denies only the checkout | run |
| G10 | Clock, local service | Nothing marks such a task | run |
| G11 | Input of a reused pass that changes during the run | `record` (1223) checks only tasks that ran | read |
| G12 | Tool replaced during the run | `record` reuses the `Context` of the start | read |
| G13 | `layout-reference` in Raven's output folder and `GEKKO_REQUIRE_LAYOUT_REFERENCES` | `layout/check.py:136-145,1068` reads both. Neither is declared in `check-runner.toml` | run |

Also found:

- **Values in the record.** `items["env:NAME"]` (589) and `items["task"]` (572) hold environment values in clear text.
- **No reuse between checkouts.** `PATH` contains the checkout path through `_.path = ["./bin"]`, although the document says the path is not in the key.
- **Slow planning.** `submodule_state` runs Git twice for each task, and every script is scanned again for each task.

What the sandbox can and cannot do (tried on this machine):

- Reading, listing or `stat` of a refused path that exists gives "Operation not permitted". Starting a refused program is refused too.
- For a path that does not exist, the answer is "No such file". `access` reveals existence as well. **The profile therefore cannot replace the recording of folder contents and absence.**

## User journey

The commands stay the same.

```
mise run check                    # reuses what is proven, runs the rest
mise run check -- --affected      # what would run and which input changed
```

- A task that always runs prints `run NAME always: REASON`.
- After an input changes, the reason names it: `entries:layout`, `outside:$raven/layout-reference`, `env:USER`, `dependency:test:metal`. It never prints a value.
- If an input of a reused pass changes while other tasks run, the run ends with `changed NAME: ITEM; run again` and exit code 1. The old record stays, because it is right for its own inputs.
- The first run after this change reuses nothing. Records of the old policy do not count.

## Invariants

- **I1.** A pass is reused only if the record has the current policy version, all items are equal, and the products it read are equal.
- **I2.** What a reusable task can read is recorded, refused, or a store named in the configuration with a reason. "Limits" lists the rest. The names in the folders of `[outside] listed` are such an exception.
- **I3.** A task that ran without the runner's profile is never recorded or reused. This covers `nested_sandbox` tasks and a machine without a working `sandbox-exec`.
- **I4.** A task with `always`, and a task that depends on one, is never recorded or reused. An old record for it is ignored.
- **I5.** A pass is written only if a fresh snapshot after the task equals the one before it, tools and outside paths included.
- **I6.** A run succeeds only if the inputs of every reused pass are equal in a fresh snapshot after the last task.
- **I7.** Each environment variable that reaches a task is fixed by the runner, part of the key, or refused. A record contains digests of values only.
- **I8.** Failed, stopped, killed and timed-out tasks are never reused (as today).

## Design

Everything stays in `scripts/check_runner.py`, standard library only. Repository facts stay in `check-runner.toml`. No Odin package changes, so there are no new threads or pointers to own. Low-level code: none. Gekko gaps: none.

### Items of a key

`INPUT_POLICY = 2` is a new constant. Raise it whenever the meaning of an item changes.

| Item | Content |
|---|---|
| `policy` | `INPUT_POLICY`. The record also has the field `policy`; `read_record` refuses any other value or a missing one |
| `file:NAME` | as today |
| `entries:DIR` | sorted names and kinds (`f`, `d`, `l`, other) really in the folder, from `os.scandir`. Replaces `names:` |
| `absent:NAME` | a `reads` entry that does not exist |
| `ignored-names` | names and kinds of the ignored paths of the checkout. For a whole-tree task also their digests. The names left out of `entries:` are left out here too |
| `dependency:NAME` | key of each task in the closure that is not a producer |
| `env:NAME` | SHA-256 of the value |
| `task`, `config` | as today, but with digests in place of the values of `task.env` and `[env]` |
| `outside:NAME` | state of one outside path, `absent` included. `outside:/` holds the names in `/`, which every program may list |
| `tool:NAME`, `tool-files:NAME` | version and path; inventory of the installation |
| `zone`, `displays`, `preferences` | see "Outside the checkout" |
| `git:HEAD`, `git:branch`, `git:index`, `git:config`, `git:packed-refs`, `git:modules` | see "Git"; only for a task that may read `.git` |

**`entries:`** is recorded for:

- the root;
- every ancestor folder of an input file;
- every folder the profile allows to list, with all folders below it, empty ones included;
- every folder of the checkout for a whole-tree task, except below ignored folders.

Left out by name are `.git`, `__pycache__`, `.DS_Store`, `.raven`, `_apalache-out` and the configured `tools`. The profile refuses the data of `__pycache__` and `.DS_Store`; Python then uses the source. An error while listing makes the task unrecordable (`unreadable: DIR`), never empty.

**Links.** For a link among the inputs the target is an input too: a file through `Scan.file`, a folder through `Scan.subtree`, a submodule through its own item. A link in `tree.links`, tracked or not, whose target leaves the checkout is a `ConfigError` that names it, unless the target lies in an `[outside] keyed` path. Gekko has two tracked links; both stay inside (`lean-odin`, `text/sweep/replay/sut/index.odin`).

### Products

A product is a file or folder that another task writes: the configured `tools`, and `$out/NAME` pairs. Its content can change after planning, because the producer runs first. It is therefore not part of the key.

- A record gets a field `products`: name to digest, `absent` included.
- The runner takes the digests when the task starts (its dependencies have finished) and again when it ends. A difference means "not recorded".
- A record is usable only if the digests are equal now. A removed `bin/raven` therefore starts the task and its producer.

### Outside the checkout

The profile refuses `file-read*` for `/` and then allows, in this order:

1. **System folders covered by the OS build item:** `/System`, `/usr`, `/bin`, `/sbin`, `/dev`, `/Library`, `/private/etc`, `/private/var/db`, `/private/var/select`, `/private/var/folders`, and the Xcode chosen by `xcode-select`. `/usr/local` stays refused. `/Library` and `/private/etc` can be edited without an OS update, so `/Library/Fonts`, `~/Library/Fonts`, `/private/etc/hosts` and the version files of Xcode and the command line tools are items.
2. **Installations of the mise tools and the `mise` program**, with their inventory as `tool-files:NAME`. An inventory holds path, mode, size, inode, both times and link text. Replacing a file changes its change time, which a program cannot set back. All four installations together took 0.45 s (24,663 entries).
3. **`[outside] keyed` paths**, digest for a file and inventory for a folder. Every step of a chain of links is allowed and recorded, not only the last target.
4. **`[outside] stores`**, named with a reason and not recorded.
5. **The private `TMPDIR`, and this checkout's build and Raven folders.** An entry that already exists directly in one of these two folders when the task starts is refused, unless it is a store, a product or a declared `retained` path. Both folder literals also get `deny file-read*` after the subtree grant. Rule 7 restores the configured Raven listing.
6. **Ancestors of all these paths**, and the links `/var`, `/etc`, `/tmp`: literals with `file-read-metadata` only. That is enough for `stat`, for following a link and for reaching a child. It does not allow listing.
7. **Listings:** `file-read*` for the literals `/` and `[outside] listed`.

**Listings.** `file-read*` on the literal of a folder allows listing it; `file-read-metadata` does not. A listing is therefore allowed only where a program needs it (tried on this machine):

| Folder | Who needs it | Treatment |
|---|---|---|
| `/` | every program; without it the start ends with "Abort trap" | allowed, recorded as `outside:/` |
| Parents of the checkout (`$parents`) | Odin's `os.get_absolute_path` with a relative path. It links the old `realpath` of macOS, which must list **every** parent of the working folder. Without it `raven lean olean` reports "is not under RAVEN_LEAN_SRC=." | allowed by `[outside] listed`, not recorded |
| `$raven` | Raven opens it before it creates a run folder (`vendor/raven/cli/run_dir_posix.odin:18`) | same |

The names in the last two folders change with every run and every other session, so recording them would end all reuse. The contents of their entries stay refused. All other ancestors, `$HOME` included unless it is a parent of the checkout, and `$build` cannot be listed. `mise` then warns that it cannot scan `installs/NAME`; this is harmless.

A refused outside path gives "Operation not permitted" and does not kill, because system libraries probe many paths. The result cannot depend on the content.

**Whole-tree tasks get a profile too.** They may read the checkout. Ignored paths, `.git` without Git items, `__pycache__` and `.DS_Store` are refused without a kill, so that a tree walk continues. Bounded tasks keep the fatal rule inside the checkout.

**Checkout reads of a bounded task.** Two rules of the old profile must stay:

- `file-read-metadata` on the direct child folders of every listed folder, the root included. Odin and Raven call `stat` on each entry of a package folder. A refusal kills them, for example `shapes` with its imports `gpu`, `metal` and `gputest`. The names and kinds of these folders are in `entries:`; their contents stay refused.
- `mise.toml` for a task that starts `mise`. It is then an input, `file:mise.toml`. The old profile allowed it without recording it. The scan finds the word `mise` in the command and in the scripts it follows.

**Network.** `network-outbound` is refused, Unix sockets included. Listening is allowed, because `verify:nested-svg` listens to prove that nothing connects. `localhost = "reason"` allows connections to this machine for a task that starts its own server. A task that uses a server it did not start needs `always`.

**Other state, the same for every task:** `zone` is the target of `/etc/localtime`. `preferences` is the digest of `AppleInterfaceStyle`, `AppleAccentColor`, `AppleLocale`, `AppleLanguages` and `reduceMotion` of `com.apple.universalaccess`; a value that cannot be read is recorded as `unreadable`. `displays` is the digest of `system_profiler -json SPDisplaysDataType` (0.4 s) and applies only to tasks with `exclusive = ["screen"]`.

### Environment

| Variable | Treatment |
|---|---|
| `TERM`, `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1`, `GIT_OPTIONAL_LOCKS=0`, `MISE_OFFLINE=1`, `PYTHONDONTWRITEBYTECODE=1` | fixed |
| `MISE_TRUSTED_CONFIG_PATHS` | fixed to the checkout; without it `mise` inside a task refuses `mise.toml` under the profile (seen) |
| `HOME`, `USER`, `LOGNAME`, `LANG`, `LC_*`, `MISE_*_DIR`, build roots, release and controls switches, `pass_env`, `switches`, `task.env`, `[env]` | key, as digest |
| `MISE_CACHE_DIR`, `MISE_STATE_DIR`, `MISE_GLOBAL_CONFIG_FILE` | private to one run, in `RUN_ENV`: two folders and an empty file `mise-global.toml` in the private `TMPDIR`. `mise` takes locks in its state folder, and the tools of the user's own configuration are not visible under the profile. A value of the caller is not used |
| `MISE_TASK_DIR` | removed; it describes the wrapper task |
| `TMPDIR`, `TMP`, `TEMP`, `CHECK_RUN_TOKEN`, `CHECK_UNDER_RUNNER`, `CHECK_HELD`, `CHECK_COMPILE_LOG` | private to one run, in the constant `RUN_ENV` with this reason |
| anything else | does not reach the task |

The item `checkout` is the digest of the checkout path. With `relocatable = "reason"` in the configuration it is left out, and `PATH` entries below the checkout are written relative to it. Gekko does not set it. Bukko does, because it shares passes between checkouts.

### Git

`.git` is refused unless the task may use Git. That is the case if the scan finds any Git call (now also `git config`) or the task has `git = "reason"`. The profile then allows single files, never a whole Git folder. In a main clone the folder of the worktree is `.git` itself, with all branches, logs and other worktrees. The rule is the same for a main clone, a linked worktree and each submodule:

| Folder | Allowed | Item |
|---|---|---|
| Git folder of the worktree | `HEAD` | `git:HEAD` |
| | `index` | `git:index` |
| | `config.worktree`, `commondir`, `gitdir` | `git:config` |
| Common Git folder | the file of the branch that `HEAD` names, `absent` included | `git:branch` |
| | `packed-refs` | `git:packed-refs` |
| | `config`, `shallow`, `info/exclude`, `info/attributes` | `git:config` |
| | `objects` as a subtree, and the folders named in `objects/info/alternates` | none, see "Limits" |

- The two Git folders, their `refs` and the ancestors of every allowed file get `file-read-metadata` only. Git needs this to recognise a repository.
- The common `HEAD` is refused in a linked worktree. It is the branch of another checkout.
- `git:modules` holds the same facts for the Git folder of each submodule, nested ones included.
- A missing file from the table is part of its item as `absent`.
- If `extensions.refStorage` is not `files`, a Git task is not reusable.

Loose branches, `logs`, `worktrees`, `refs/stash` and `FETCH_HEAD` are refused, so another session's commit does not disturb a run. If another session packs its references, `packed-refs` changes and the Git tasks run again; that is the safe side.

Tried with Git 2.56 in a main clone and in a linked worktree with a branch `feature/side`, each with a submodule: `rev-parse HEAD`, `show`, `status`, `diff`, `ls-files` and `submodule status` work, `rev-parse other` fails. In this checkout the output of these commands equals that without a profile, with one exception: `git submodule status` labels Raven `remotes/origin/main` instead of `heads/main`. Its two readers in `pixel_buffer` only log the text.

**A refusal is not always an error.** `git reflog`, `branch` and `for-each-ref` end with exit code 0 and leave out what they cannot read. This is safe, because the result does not depend on the hidden content, but a test must compare the output and not the exit code.

### Never reused

Two new keys for a task, each with a non-empty reason:

- `always = "reason"`: the task runs in every run that includes it. It starts without a profile, because nothing is recorded.
- `nested_sandbox = "reason"`: the same effect, for a task that starts `sandbox-exec` itself. macOS refuses a second profile.

`Runner.decide` treats a task that depends on one of these the same way. Its reason is `always: depends on NAME`. Producers are decided afterwards in the same loop, so they start when needed.

### Check before success

`Runner.summary` calls the new `Runner.recheck()` if the run would succeed and reused at least one pass:

1. Build a fresh `Context`, `Tree` and `Digests`.
2. Compute the keys of all tasks of the run again, in the same order as `decide`, because `producer:` and `dependency:` items hold keys of other tasks.
3. For each reused task compare all items with those of its record, and take the digests of its `products` again.
4. A difference sets the status `changed`, prints the item, adds `changed` to the counts in `summary.json`, and gives exit code 1.

There is no shortcut that skips step 2 or 3. An equal `Context` and `Tree` say nothing about empty folders, `absent:` paths, `retained` paths, outside paths or products. The work stays small because all tasks share the fresh caches ("Speed"). If a producer that ran writes a different product, the reused pass is reported as `changed` and its task runs next time.

An error in these steps also gives exit code 1. A signal keeps its own exit code.

### Speed

Do this first; it makes the second snapshot affordable. All caches live in `Tree` or `Digests`, so a new snapshot starts empty.

- `submodule_state`: one result per snapshot. Add its ignored files, except those below `submodule_outputs`.
- `Scan`: keep the result of parsing one file, and look up folders in `tree.children` instead of trying every word.
- `Tree.under`: an index by folder.
- Digest of `git ls-files`, `HEAD` and the profile facts: once per snapshot.

Target: at most 20 s of CPU for planning and the check at the end together.

### Configuration

New keys at the top level: `not_paths`, `shared`, `submodule_outputs`, `switches`, `relocatable`, `env_values`, and the table `[outside]` with `keyed` (list), `stores` (path = reason), `listed` (path = reason) and `mise_tools` (list of `NAME@VERSION`). New keys for a task: `always`, `nested_sandbox`, `localhost`, `git`, `retained`. Wrong types, empty reasons and paths with `..` are a `ConfigError` (exit 2).

- `not_paths`: words that are never paths, for all tasks. `shared`: `reads` for all tasks.
- `switches`: caller variables that reach every task, as a table from name to allowed values.
- `env_values`: the value to use for one exact `[env]` template.
- `retained`: paths `$raven/NAME` or `$build/NAME`. They are recorded as `outside:` with their content, absence included.

New command line option: `--root DIR` before the subcommand. It sets the checkout when the runner file lives in a submodule.

Content for Gekko (add to the existing file):

```toml
[outside]
keyed = ["~/.config/raven/config.toml", "~/.config/git/ignore", "~/.quint"]
[outside.stores]
"$raven/program-store" = "Raven checks the digest of each stored program against its key"
"~/.cache/raven" = "Compile and verify slots: lock files without results"
"$checks" = "Compiled tests and locks of this runner; the key of a binary holds its sources"
"$raven/audit" = "Scratch parent of raven lean olean; each command makes and reads its own folder with a random name"
[outside.listed]                  # names only; the contents stay refused
"$parents" = "Odin resolves a relative path with the old realpath, which lists every parent of the checkout"
"$raven" = "Raven opens this folder before it creates a run folder"

[tasks."test:layout"]             # add to the existing entry
retained = ["$raven/layout-reference"]
pass_env = ["GEKKO_REQUIRE_LAYOUT_REFERENCES"]
```

`$parents` stands for all parents of the checkout except `/`. `$checks` is `$ODIN_BUILD_ROOT/check-runner/bin` and `locks`. The folders `passes` and `times` are refused.

### Tasks that lose reuse

| Task | Reason | Last recorded time |
|---|---|---|
| `verify:formal` | reads Raven's verdict store and the Veil installation, which its own runs change. Raven reuses its parts by their own keys | 35 s |
| `verify:copy-stalls` | verdict from measured times | 27 s |
| `smoke:scene-paint`, `smoke:motion` | show a window; the window server and other windows are live state | 87 s, 18 s |
| `verify:resident-window`, `verify:window-capture`, `verify:window-backdrop`, `verify:window-retirement`, `verify:draw-helpers`, `verify:window-text`, `test:window` | same | 103, 16, 20, 44, 77, 175, 12 s |
| `test:status-item` | adds a menu bar item | 17 s |
| `test:scene-paint` | the windowless background-smoke contract inspects the live process table through setuid `/bin/ps`, which macOS refuses inside the sandbox | 164 s |
| `verify:triangles` | Raven owns the retained Lean verdict | under 1 s |
| `test:triangles` | depends on the always-run scene-paint and triangle proof checks | 6 s |
| `verify:safety` | fetches the base commit if it is missing | 6 s |
| `verify:check-runner`, `verify:raven-output`, `test:check-runner` | start `sandbox-exec` or run the runner in fixture checkouts | 134 s, 182 s, new |

The times come from `check-runner/times/gekko`. Their load is not known, and they may include compilation. The window tasks run one after another and add up to 569 s, too close to the limit of 10 minutes. If the measured unchanged run is above it, take the screen lock only around the native part, as `scene_paint/check.py:1278` and `status_item/check.py:1040` do. Do not make an unbounded task reusable to save time.

`verify:unattended-window` stays reusable: it never orders a window, and `displays` is recorded. All other tasks stay reusable under a profile. If one turns out to need something unbounded, add it to this list with its reason. Extra tasks (`--all`): `verify:dialogs`, `verify:accessibility` and `verify:resident-unattended` get `always`; `verify:scene` too, as it reads the Veil store.

### What Bukko can drop

After Bukko pins this runner, `check-runner-bukko.toml` merges into `check-runner.toml`, and these overrides in `scripts/bukko_check_runner.py` go:

| Override | Replaced by |
|---|---|
| `cr.ROOT = root` | `--root` |
| `load_mise`, `load_config`, `extension` | `env_values`, the new keys |
| `Tree`, `Tree.under`, `Scan` (`literal`, `text`, `odin`, `python`) | indexes and caches, `not_paths` |
| `scan_task` | `shared`, `git`, `nested_sandbox` |
| `submodule_state` | one state per snapshot, `submodule_outputs` |
| `Context` (`expand`, `outside_snapshot`, `displays`, `git_paths`) | `[outside]`, `switches`, `displays`, Git rules |
| `task_inputs`, `inventory` | items above, `relocatable` |
| `read_record`, `Runner.difference`, `Runner.record` | `always`, policy version |
| `sandbox_profile`, `profile`, `Runner.start`, class `Active` | outside profile |
| `Runner.flush`, `Runner.summary` | fresh snapshot in `record`, `recheck` |

What remains for Bukko: `private_paths` needs no rule, since those folders are refused by default. `Runner.reap` also deletes the record of a stopped task; move that here too. The seeds check stays in Bukko's tests. The 27 `nested_sandbox` tasks lose reuse; that belongs in Bukko's own time plan.

Duplicated between Emaki and Bukko, as Bukko's design records: `scripts/check_modes.py` and `scripts/check_odin_parity.py`.

### Failure paths

| Event | Result |
|---|---|
| Folder or file cannot be read while recording | task runs, pass not recorded |
| Record damaged, old policy, or without `products` | treated as missing |
| Outside path disappears between two snapshots | recorded as `absent`, so it is a difference |
| Fresh snapshot in `record` fails | "not recorded: REASON", the task still counts as passed |
| Fresh snapshot in `recheck` fails | exit 1 |
| Invalid configuration | exit 2 before any task starts |

## Public interface of the changed functions

```python
INPUT_POLICY = 2
RUN_ENV: frozenset[str]
class Inputs(NamedTuple): items: dict; files: list; whole: list; stamps: dict; unbounded: list; directory_reads: tuple
def path_state(path, digests) -> str                    # "absent", or kind and digest; follows no link
def link_chain(path) -> list[Path]                      # each link and the final target
def inventory(path) -> str                              # digest; raises OSError if it is incomplete
def entries(path, skip) -> list[list[str]]              # sorted [name, kind]
def products(ctx, node) -> dict[str, str]
def always_reason(config, nodes, name) -> str | None    # own reason, or "depends on NAME"
def Runner.recheck(self) -> list[tuple[str, str]]       # (task, first changed item)
```

`Inputs.unbounded` is new: reasons why a result must not be recorded. `whole` keeps its meaning (the scan could not bound the files), but no longer means "without a profile". The helper part (`odin_binary`, `run_tests`, `parallel`, `exclusive`) keeps its interface.

## Model

Copy `reuse.qnt` from the notes to `tests/check_runner/reuse.qnt`. It has four inputs (file, listing, outside path, service), each absent or with one of two contents, and a random set of inputs that the task reads. Anyone may change an input at any time.

- `safe`: whenever a run is declared passed with a reused verdict, all inputs the task reads equal those of the recorded pass.
- `neverReused` and `neverRefused` must be violated. They show that reuse happens and that a late change is caught.
- Four controls must violate `safe`: `stepNoRecheck`, `stepNoListing`, `stepOldPolicy`, `stepUnbounded`.

In `raven.json`: `"tests/check_runner/reuse.qnt": {"verify": ["safe"], "refute": ["neverReused", "neverRefused"]}`. `verify:formal` then checks it in its one `raven verify`. The four controls run with `ODIN_CHECK_CONTROLS=1`, like `progressControl`. The model does not show that the code records every input; the fixture tests do. Lean: nothing, there is no arithmetic.

## Tests

Two new files, so that they can run beside each other: `tests/check_runner/test_reuse.py` (inside the checkout, decisions) and `tests/check_runner/test_outside.py` (outside, environment, tools). They use `Case` from `support.py`: private build root, stub `mise`, small repositories. They make no sound, show no window, and use only a loopback server of their own.

**The expectation is independent of the runner.** Each case has a check whose verdict follows from the changed input alone, for example `test ! -e pkg/new`. The helper `hole(repo, change)` does this:

1. Run: passes. Run again: nothing runs.
2. `change()`.
3. Run the command of the task directly with `sh`, without the runner. It must fail. This proves that the input decides the verdict.
4. Run normally. Expected: the task ran and exit 1. Before the repair: reused and exit 0.

| Test | Change | Gap |
|---|---|---|
| `test_new_file_in_covered_folder`, `test_new_child_folder`, `test_empty_folder` | file, folder with a file, empty folder in a listed folder | G1 |
| `test_file_becomes_folder` | kind of an entry changes | G1 |
| `test_absent_declared_path`, `test_absent_ignored_path` | the path appears; the second one is ignored by Git and the task has the whole tree | G2, G3 |
| `test_link_target_inside`, `test_link_leaves_checkout` | target content changes: runs again; link leaves the checkout: exit 2 that names it | G4 |
| `test_dependency_product`, `test_dependency_source` | `$out/NAME` replaced or removed; source of a dependency that is not a producer changed | G5 |
| `test_environment_is_keyed` | `USER`, `LOGNAME`, `HOME`, `LC_ALL`, one `pass_env` variable, one after another | G6 |
| `test_no_value_in_record` | a random secret in `pass_env`, `task.env` and `[env]`; its text is in no file below `passes` | I7 |
| `test_tool_replaced_in_place` | same path, version, size and modification time (`os.utime`) | G7 |
| `test_git_hidden_from_the_scan` | a script builds the word `git` at run time: the call fails; with `git = "reason"` it passes and runs again after an amended commit | G8 |
| `test_other_branch_is_refused` | in a main clone and in a linked worktree, each with a submodule: a Git task asks for another branch and fails; `git reflog` prints nothing; a commit on that branch leaves the pass of a proper Git task reusable | G8 |
| `test_git_config_is_keyed` | `config.worktree`, `info/exclude` and `packed-refs` appear or change: the Git task runs again | G8 |
| `test_parent_listing_is_refused` | the task lists the parent of a `keyed` path, then the build folder: refused; `stat` of both and reading the `keyed` file work; a folder in `listed` can be listed, but a file in it cannot be read | G9 |
| `test_outside_file_is_refused`, `test_outside_keyed` | undeclared: refused; declared: absent, present, changed, absent again | G9 |
| `test_retained_output_is_refused` | file left in the build folder by an earlier run | G9 |
| `test_always_and_dependant`, `test_clock` | both tasks run every time and leave no record; a threshold on `time.time()` | G10 |
| `test_service_is_refused` | loopback server of the test changes its answer; without `localhost` the task cannot connect; with `always` it sees the new answer | G10 |
| `test_nested_sandbox_is_never_reused` | the task starts `sandbox-exec` itself | I3 |
| `test_change_during_the_run` | input of a reused task changes while a second task waits for a file: exit 1, item named, next run runs the task. One case each: tracked file, new empty folder, absent `reads` path, `retained` path, `keyed` path, product, source of a dependency | G11 |
| `test_tool_changes_during_the_run` | the running task's tool is replaced: pass not recorded | G12 |
| `test_layout_reference` | runs the real `reference_hashes` of `layout/check.py`: absent, incomplete, valid, absent, with the switch off and on | G13 |
| `test_old_policy_is_ignored` | a record with valid digests but policy 1 or no policy | I1 |
| `test_unchanged_run_reuses` | bounded, whole-tree and Git task, `__pycache__` and `.raven` created in between: nothing runs | reuse stays |
| `test_relocatable` | equal second checkout: runs without the key, reuses with it | environment |

A refused read inside the checkout must not kill a program during tests. Use `read_probe.py`, as today.

**Existing tests.** Keep them all. The fixture tool folder is allowed as the installation of the stub tool. The Python interpreter is not: `test_inputs.py:31` links `tool/bin/python` to `sys.executable`, which lies in the mise installation of the real project. The stub `MISE` in `support.py` must therefore report a second tool `python` with `sys.base_prefix` as its `install_path`. Fixture repositories have no `[outside.listed]` unless a test needs it. `self.mark` writes to `self.out`, which stays possible because only reading is refused. Some tests read from `self.out` inside a task (`test_force_and_a_later_failure`, `test_killed_supervisor...`). Give those fixtures an `[outside] keyed` entry or `always`, whichever keeps the meaning of the test, and say so in the report.

### Mutation controls

Add them to `CONTROLS` with the test that must fail. The first four are the minimum; one per repair is expected.

| Control | Change | Must fail |
|---|---|---|
| R1 | `entries:` items left out | `test_empty_folder` |
| R2 | `recheck` returns an empty list | `test_change_during_the_run` |
| R3 | `always` ignored in `record` and `decide` | `test_clock` |
| R4 | policy version not compared | `test_old_policy_is_ignored` |
| R5 | the general outside refusal removed | `test_outside_file_is_refused` |
| R6 | `USER` left out of the key | `test_environment_is_keyed` |
| R7 | `tool-files:` left out | `test_tool_replaced_in_place` |
| R8 | `dependency:` left out | `test_dependency_source` |
| R9 | products not compared | `test_dependency_product` |
| R10 | retained entries not refused | `test_retained_output_is_refused` |
| R11 | ancestors get `file-read*` | `test_parent_listing_is_refused` |
| R12 | the Git folder of the worktree allowed as a subtree | `test_other_branch_is_refused` (main clone) |
| R13 | `recheck` compares only tracked files | `test_change_during_the_run` (empty folder, product) |

Existing controls M2, M5, M6, M11, M12, M13 and M15 replace text that this change touches. Keep their meaning and adjust the text. M13 must still leave the release setting out of the key.

## The new mise task

```toml
[tasks."test:check-runner"]
description = "Verify that the check runner reuses a pass only when every recorded input is equal: folders, absence, links, products, environment, tools, Git, outside files and late changes"
depends = ["build:raven"]
run = "python -B tests/check_runner/check.py --part reuse"
```

Add `"test:check-runner"` to `[tasks.test] depends`, after `"verify:check-runner"`. In `check-runner.toml`:

```toml
[tasks."test:check-runner"]
nested_sandbox = "Applies sandbox profiles in fixture repositories"
```

`tests/check_runner/check.py` gets `--part runner|reuse`, default `runner`. A part has its own list of files, controls and model refutations, and its own label in the last line. `--part reuse` also calls `formal_part.modelled("tests/check_runner/reuse.qnt")`, so it fails if the model is missing from the plan of `verify:formal`.

## Files

| File | Change |
|---|---|
| `scripts/check_runner.py` | the design above |
| `check-runner.toml` | `[outside]`, `always`, `nested_sandbox`, layout entry |
| `mise.toml` | new task, suite entry |
| `raven.json` | model entry |
| `tests/check_runner/reuse.qnt`, `test_reuse.py`, `test_outside.py` | new |
| `tests/check_runner/check.py`, `support.py`, `test_inputs.py`, `test_runner.py` | parts, controls, adjusted fixtures |
| `docs/migration/check-runner.md` | behaviour, configuration, Git, limits, adoption |
| `docs/migration/gekko-check-reuse.md` | section "Results" |

## Implementation instructions

1. Read this document, `docs/migration/check-runner.md` and section B5 of both reports. Copy `reuse.qnt` from the notes to `tests/check_runner/` and add the `raven.json` entry. Run `bin/raven verify tests/check_runner/reuse.qnt` once and keep the log.
2. Measure "before" with the unchanged runner: the CPU and wall time of `mise run check -- --affected`. If the load allows it (below the number of cores), run `mise run check` twice and take the second time. Write down the load. If the machine is too busy, report that and do not estimate.
3. Write `test_reuse.py` and `test_outside.py` with the helper `hole`. Run them against the unchanged runner and save the log as `before.log` in the notes. Each reproduced case must fail because the pass was reused, not for another reason. Tests of new configuration keys fail with exit 2 at this point; list them separately.
4. Make planning faster ("Speed"). Before and after, dump the keys of all tasks and compare them; they must be equal in this step.
5. Add `INPUT_POLICY`, the digests of environment values, and `HOME`, `USER`, `LOGNAME`, `checkout`. Fix the variables in the table.
6. Add `entries:`, `absent:`, `ignored-names` and link targets. Remove `names:`.
7. Add `dependency:` and `products`.
8. Add `always` and `nested_sandbox`, the propagation to dependants, and the refusal in `read_record`, `record` and `decide`.
9. Add tool inventories, `[outside]`, `zone`, `preferences`, `displays` and `retained`. Compute them again in `record`.
10. Rewrite `sandbox_profile` in the order given above. First the outside rules, then the rules of the checkout, then Git, stores and retained entries. In a macOS profile the last matching rule wins, but a rule for `file-read-data` or `file-read-metadata` beats one for `file-read*`, whatever the order (tried). So:
    - Use `file-read*` for every `deny`, and for every `allow` of contents or of a listing. Never write a rule for `file-read-data`: a later `allow file-read*` would not lift it.
    - Use `file-read-metadata` only in `allow` rules, for folders that must not be listed: the ancestors outside and inside the checkout, `$build` and the Git folders.
    - Never use `file-read*` for an ancestor, except `/` and `[outside] listed`.

    Give whole-tree tasks a profile.
11. Add `recheck` and the status `changed`.
12. Add the remaining configuration keys (`not_paths`, `shared`, `submodule_outputs`, `switches`, `relocatable`, `env_values`, `mise_tools`, `--root`) with one small test each in `test_reuse.py`.
13. Write the entries of `check-runner.toml`. Then run the real tasks that show no window in groups of about eight: `mise run check -- TASK...`. For each refused read find the reader and choose the narrowest answer: `reads`, `retained`, `keyed`, a store with a reason, or `always`. Never allow a whole home folder. Leave the window tasks to a run that the owner expects.
14. Add the controls R1 to R13 and adjust the seven existing ones. Run both parts of `check.py` with `ODIN_CHECK_CONTROLS=1`.
15. Add the mise task and the suite entry. Run `test:check-runner`, `verify:check-runner`, `verify:check-modes`, `verify:safety` and the type check of the slice.
16. Run the unchanged suite again as in step 2 and write "Results": times and load before and after, the number of reused tasks, the final list of tasks that lost reuse, and each entry of `[outside]` with its reader. Update `docs/migration/check-runner.md`, including the sentences on Git, limits and the checkout path that are no longer true.

If the work must be cut, stop after step 11 with steps 13 to 16 done. Step 12 then remains for the next slice, and Bukko keeps the matching overrides.

## Limits

- **Clock and random numbers.** Neither can be refused. A task whose verdict depends on them is found by review. Functional tests with generous deadlines stay reusable.
- **System services other than the network.** Preferences are read through a daemon. Only the listed values are recorded.
- **A path computed at run time that is absent, in a folder without any input.** Its appearance is not noticed. The next run of a bounded task that finds it is killed, so it cannot pass with it.
- **Entries created by other tasks at the same time** in the build and Raven folders are readable. Their names are random.
- **Names in the parents of the checkout and in `$raven`** can be listed and are not recorded. No Gekko check is known to depend on them; review has to keep it so.
- **Git objects** are not recorded. An object's name is the digest of its content, so what a task read cannot change. An object can only appear or be deleted, for example by `git gc`.
- **Metadata of ancestors** (existence, times) can be read and is not recorded.
- **`/private/var/folders`** holds caches of macOS and is not recorded.
- **Order.** A task that starts before another one has finished is not a dependency. `after` gives no key.
- **Any process of the user can write a record.** Records detect damage, not forgery.
- **The store of compiled tests** (`odin_binary`) does not notice `#exists` or a library that the linker finds outside the checkout. No Gekko source uses `#exists` today. Left open.
- **Emaki and Bukko** need their own slices to adopt the new pin.


## Results

All 42 windowless checks in the production acceptance run passed. The unchanged run reused 40 of
the 42 selected checks. It ran the windowless scene-paint and triangle checks, their triangle proof
and the Raven build task. The runner also reused `builds:prepare`, for 41 reused records in total.

The runner now writes policy 2 records and rechecks every reused task against a fresh input and
product snapshot before success. An initial run with this policy invalidates older records.
The two new fixture files cover real listings, absent paths, links, dependencies and products,
environment values, in-place tool replacement, Git metadata, outside reads, retained layout
references, and late changes. The explicit directory reader also rejects an unapproved outside
link in an ignored source directory. A special file in an observed directory prevents reuse.

| Command or workload | Wall | CPU | Initial one-minute load | Result |
|---|---:|---:|---:|---|
| Base suite planning with `--affected` | 608.27 s | 78.55 s | 39.42 | 61 tasks selected |
| First repaired suite planning with `--affected` | 524.86 s | 51.00 s | 46.31 | 62 tasks selected with policy 2 |
| Final suite planning with `--affected` | 14.24 s | 6.27 s | 28.45 | 62 tasks selected after snapshot caching |
| Windowless `verify:check-modes test:ui`, initial pass | 302.04 s | 109.52 s | 71.70 at task execution | Both checks passed |
| Same windowless tasks, unchanged | 4.63 s | 3.64 s | 27.79 | Two passes reused, zero tasks executed |
| Final windowless acceptance run, unchanged | 189.76 s | 83.84 s | 32.49 | 40 of 42 selected checks reused, exit 0 |

The measured windowless run took 3 minutes 10 seconds and includes the final recapture of reusable
inputs. The complete suite includes native window checks and remains unmeasured before and after
the repair. The baseline planning figure measures selection on a shared ten-core machine.

Raven ran 1,000 simulations, checked the `safe` invariant, and refuted both reuse and refusal
reachability claims in one verification. The final reuse task passed 45 fixtures. All 14 reuse
source mutants and four model controls were detected. The legacy task passed 56 fixtures and all
19 legacy controls. The final production `verify:check-modes` pass took 228 seconds.
The original runner reused five invalid fixture passes and skipped a consumer after its dependency
changed. The legacy checkout-internal link fixture exposed a refused valid initial read.

The existing always-run classifications are listed above. `verify:triangles` also always runs
because it reads the retained Raven verdict store. `test:triangles` inherits that classification.
The mode check declares `build:raven`, because its driver fixtures inspect the tool directory.
The selected Xcode app bundle is part of the system profile so Apple compiler shims can load
Xcode's frameworks. The SDK settings files enter the OS-related inputs. Inherited task log files
get metadata access so tools can inspect stdout before writing.

The production runs also caught a cold compiled-test path that reads `check-runner.toml` to
apply the store limit. Layout, atlas, quad store and popup declare it. Text emphasis and pixel
buffer validate machine-readable stdout and keep mise's stderr warnings in their full logs.
Surface-region uses the shared pinned Lean selector. The IME test builds and replays its executable
inside one private Raven directory, so a binary rebuilt by that same task is not a retained input.

| Configured outside grant | Reader |
|---|---|
| `~/.config/raven/config.toml` | Raven output-location and tool configuration |
| `~/.config/git/ignore` | Git's default user ignore file |
| `~/.quint` | Quint installation and support files |
| `$raven/program-store` | Raven's verified compiled program store |
| `$raven/audit` | Private temporary directories created by each `raven lean olean` invocation |
| `~/.cache/raven/compile-slots` and `~/.cache/raven/verify-slots` | Raven's machine-wide lock files |
| `~/.cache/raven/lean-audit` | Raven's keyed and verified compiled Lean audit program |
| `$checks` | The runner's binary cache, slot count and locks |
| `$parents` and `$raven` listings | Odin's relative path resolution and Raven's private run directory setup |

The gate still needs the operator's maintenance classification for this slice. No production
Odin, vendor sources, pin or gate files were edited. Bukko can adopt the shared switches,
environment, scanner, tool inventory, Git, sandbox and recheck policy mapped above when it updates
its pin.
