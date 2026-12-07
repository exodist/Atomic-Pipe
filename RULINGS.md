# RULINGS.md

Decisions this project's owner has already made. A recorded ruling stands
until the owner changes it.

Read this file when a decision is in front of you, not for general context.
When new evidence — a bug report, a pull request, a user request, a changed
constraint — suggests a ruling needs revisiting, flag it for the owner rather
than acting against it. See `~/projects/Agents/AGENTS.md` under "Rulings".

Newest first. Each entry gives the date, what was ruled, and enough evidence
for the next reader to judge whether the situation has changed.

Only decisions that could be raised again belong here — contentious calls,
questions likely to recur, and rulings that may need revisiting when
circumstances change. Routine decisions nobody will ever question stay out;
see `~/projects/Agents/AGENTS.md` under "What earns a place in `RULINGS.md`".

---

## 2026-12-06 — Compression is removed

**Ruling: Atomic::Pipe has no compression. Constructors croak on the old
compression options and point to compressing the data yourself and sending
it with `write_message()`. The removed methods are gone with no stubs.**

The constructor croak is now the generic unknown-option croak, see
"Constructors reject unknown options".

Measured on the current code, compression never made a local pipe faster.
Its one benefit, letting writers finish a batch without waiting for a slow
reader, works the same when the caller compresses. The owner owns every
consumer, and none used it.

Revisit if: a consumer needs transparent compression back.

## 2026-12-06 — IPC-Manager may break, DBIx-QuickORM may not

**Ruling: IPC-Manager is deprecated. Changes may break it, and no complexity
is added to keep it working. DBIx-QuickORM must keep working, and patching it
is acceptable.**

IPC-Manager reads the reader's internal `{state}` hashes. DBIx-QuickORM uses
only the public API.

Revisit if: the owner revives IPC-Manager.

## 2026-12-06 — Shared tests live once, in root t/

**Ruling: tests that apply to both backends live in the repository root `t/`
and are symlinked into `PP/t/shared` and `XS/t/shared`. Each dist ships its
own tests plus the shared ones.**

Tests are written once instead of copied. This overrides an earlier plan to
ship only focused tests in the XS dist and run the full suite against both
backends from the PP tree. How the XS dist guards against running shared tests
against a mismatched installed `Atomic::Pipe` is part of the versioning
decision.

Revisit if: version skew between the dists makes shared tests fail on CPAN
Testers.

## 2026-12-06 — Minimum perl is 5.14 for both dists

**Ruling: `Atomic-Pipe` and `Atomic-Pipe-XS` require perl 5.014.**

Was 5.010. The owner wants to avoid 5.10's known quirks. 5.14 matches
`DBIx-QuickORM`, the only reverse dependency MetaCPAN lists for `Atomic-Pipe`.
The Lyon Amendment to the Lancaster Consensus (PTS 2023) lets toolchain dists
require any perl at least ten years old, so 5.24 is the ceiling as of 2026-12.
`Atomic-Pipe` is not in the toolchain set it defines.

Revisit if: version-specific perl problems show up. The owner has approved
raising to 5.24 in that case.
