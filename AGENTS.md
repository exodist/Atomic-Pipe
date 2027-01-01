# AGENTS.md

## MANDATORY: read the universal agent rules first

This project opts into shared agent guidance while keeping its own documents
authoritative for project-specific rules and design.

- Repository: `git@github.com:exodist/Agents.git`
- Default location: `~/projects/Agents`
- This project's location: as declared in `AGENTS_OVERRIDE.md` under "Agents
  repository location", when that section is present.
- Last synced: 044d54f8291e5113177e1f89bc702cff454447ba (2026-12-18)

Use the declared location when there is one, otherwise the default. If no
checkout is there, **stop and ask the user** whether to clone it and where.
Never clone it for them, and never guess a location.

Shared documents spell their paths against the default location. When this
project declares another, read every such path against the declared one.

Check for pending syncs once, at the start of the session:

    git -C <location> log --oneline <last-synced-sha>..HEAD -- \
        AI_AND_LLM_POLICY.md templates/ agent_scripts/ SYNC.md

No output means nothing to apply. Otherwise follow "Staying in sync" in the
shared `AGENTS.md`: show the user what is pending and let them sync now or
skip it and carry on with what they came here to do. Never sync unasked.

Then read `AGENTS.md` in that checkout and follow the shared guidance this
project has adopted. It points at task-specific guides and procedures.

All documents in THIS repository take priority over the shared repository.
Read the project documents named below; `AGENTS_OVERRIDE.md` records
declarations and explicit shared-rule overrides when present.

---

## What this project is

Atomic::Pipe sends atomic messages from many writer processes over one POSIX
pipe. It splits each message into parts no larger than `PIPE_BUF` so every
`write(2)` is atomic, and reassembles them on the reader.

The repository holds one distribution per top-level directory:

| Directory | CPAN distribution | What it is |
|---|---|---|
| `PP/` | `Atomic-Pipe` | The module. Pure Perl, must install without a compiler. |
| `XS/` | `Atomic-Pipe-XS` | Optional C backend. Atomic::Pipe uses it when installed. |

Repository-level files, such as `AGENTS.md`, `RULINGS.md`,
`AI_AND_LLM_POLICY.md`, `TEMPLATE.pod` and `.perltidyrc`, live at the root. `AI_AND_LLM_POLICY.md` is
symlinked into each dist directory so it ships.

CPAN Testers: query by distribution name (`Atomic-Pipe`, `Atomic-Pipe-XS`).

---

## Canonical sources of truth

1. **`RULINGS.md`**: owner decisions, including the layout, minimum perl,
   versioning, and how far the PP code may change.
2. **`AGENTS_OVERRIDE.md`**: this project's declarations and overrides.
3. **This file**: project context and conventions.

There is no `ARCHITECTURE.md`. The WIRE FORMAT section of the POD in
`PP/lib/Atomic/Pipe.pm` describes the wire format.

---

## Testing

Tests shared by every backend live in the root `t/`. Each dist reaches them
through its `t/shared` symlink, and dzil ships them because `[GatherDir]`
sets `follow_symlinks = 1`. Tests specific to one dist live in that dist's
own `t/`.

Both backends must pass the shared tests. From the repository root:

```
# Pure Perl. ATOMIC_PIPE_NO_XS keeps an installed Atomic::Pipe::XS out of it.
cd PP && ATOMIC_PIPE_NO_XS=1 ~/projects/Agents/bin/agent-test-lock -- prove --timer -Ilib -j16 -r t/

# XS: build in place, then run the shared tests plus the XS dist's own
(cd XS && perl Makefile.PL && make)
~/projects/Agents/bin/agent-test-lock -- prove --timer -IPP/lib -IXS/blib/lib -IXS/blib/arch -j16 t/ XS/t/
```

`XS/t/backend.t` fails unless Atomic::Pipe really loaded the XS backend, so
a broken build cannot pass by quietly testing the pure-Perl code.
Set `ATOMIC_PIPE_NO_XS=1` to force the pure-Perl code with XS on `@INC`.

The suite takes about 5 seconds at `-j16`. `t/signal_writes.t` is the
slowest file, at about 3 seconds.

---

## Releasing

The two dists have their own version numbers (see `RULINGS.md`, "PP and XS
dists version independently"). Atomic-Pipe is tagged `v<version>` and
Atomic-Pipe-XS is tagged `XS-v<version>`. Both use `[FakeRelease]`, so
`dzil release` builds, commits and tags, and the owner uploads the tarball
and pushes.

To release both:

1. Run `dzil release` in `PP/`.
2. In `XS/dist.ini`, set the `Atomic::Pipe` prerequisite to the version just
   released, and commit that.
3. Run `dzil release` in `XS/`.

Releasing only one dist skips the other's steps. An XS release still needs
step 2 when PP has moved on since the pin was last set.

When `ABI_VERSION` changes, set the `Atomic::Pipe::XS` recommendation in
`PP/dist.ini` to the first XS version that has the new one, and release both
dists together.

---

## Related repositories

- `~/projects/exodist/DBIx-QuickORM` (`DBIx-QuickORM`): `DBIx::QuickORM::Handle`
  forks queries and returns results through `pair()`, `write_message()`,
  `read_message()`, `blocking()`, `eof()`, and `close()`, sending
  Storable-frozen bytes. It must keep working. Patching it is acceptable when needed.
- `~/projects/exodist/IPC-Manager` (`IPC-Manager`) is deprecated.
  `IPC::Manager::Client::AtomicPipe` reads the `STATE` constant and the
  reader's `{state}{buffers}` and `{state}{parts}` hashes. Breaking it is
  acceptable. Do not add complexity to keep it working.
- `~/projects/exodist/IPC-Shepherd` (`IPC-Shepherd`) is the planned base for
  yath. Its shepherd and sheep processes exchange output and messages in mixed
  data mode. IPC-Shepherd uses `pair()`, `from_fh()`, `write_fifo()`,
  `read_fifo()`, `get_line_burst_or_data()`, `read_message()`,
  `write_message()`, `blocking()`, `eof()`, `close()`, `rh()` and `wh()`, and
  it handles the `error` record for lost messages. It must keep working on
  every platform yath targets, GNU/Hurd and Windows included. On Hurd,
  messages from several writers to one of its named channels can arrive mixed
  together. See "Named FIFOs with several writers stay non-atomic on GNU/Hurd"
  in `RULINGS.md`. Patching it is acceptable when needed. IPC-Shepherd's
  `AI_DOCS/2026-12-21-yath-pipe-model.md` describes its pipe model.

---

## Architecture quick-reference

- Each message part is a 16-byte `pack("l2L2", pid, tid, part_id, size)`
  header and its data, with part ids counting down to 0. Bit 30 of `size`
  (`0x40000000`) marks a message whose string was stored as UTF-8, and bit 29
  (`0x20000000`) marks every part but a message's first. In mixed
  data mode a burst is `\x0E \x11 <2-byte length> <4-byte check> <data>` and a
  message part is `\x0E \x10 <header> <4-byte check> <data>`. The check lets
  the reader reject printed bytes that only look like a frame. Mixing
  Atomic::Pipe versions across a pipe is unsupported (see `RULINGS.md`), so
  the format may change.
- Object state lives in the blessed hash under the key names defined by the
  `use constant` block in `Atomic::Pipe`. Callers outside the module read
  some of it (see Related repositories).
- The XS backend (`XS/XS.xs`) reads and writes the same hash fields as the
  pure-Perl code and calls back into it for anything off the hot path
  (`flush()`, `throw_invalid()`, `_get_tid()`, `_assemble()` for parts that
  break a message, and the saved `_pp_*` methods for debug reads, for failed
  reads, for reporting lost messages, and for writes while earlier output
  waits). Changing any of those names or fields means
  bumping `$Atomic::Pipe::XS::ABI_VERSION` and the number Atomic::Pipe checks
  for, together.
- Tests that hook pure-Perl internals (`_write_burst()` and the like) do not
  exercise the XS backend. Shared tests write raw frames instead.
