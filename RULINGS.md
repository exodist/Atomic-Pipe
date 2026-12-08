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

## 2026-12-22 — Mixed-mode frames carry a 4-byte header check

**Ruling: every mixed-mode frame carries a 4-byte check after its length or
header. A burst is `\x0E \x11 <2-byte length> <check> <data>`, and its check
is `length ^ 0xA55A3CC3`. A message part is `\x0E \x10 <16-byte header>
<check> <chunk>`, and its check is the 32-bit sum of the header's four
big-endian 32-bit words, XOR `0xA55A3CC3`. The reader takes bytes for a frame only when
the check matches and the length fits in one atomic write. A frame header cut
off at EOF is line text.**

The owner plans to run test output through mixed data mode, and a test may
print binary data. With the length check alone, up to 59% of candidate false
bursts and 31% of candidate false message parts were taken for frames on
structured data (packed structs, Storable, x86 code). On random bytes the
rates were about 1 in 16 and 1 in 130,000. With a 4-byte check, none of about
210 million offsets passed, across random, image, gzip, ELF, struct and
Storable data. A 2-byte check let through about 1 in a million and cost the
same as the 4-byte check.

Rejected: a checksum of the data, which the reader can test only after the
claimed length has arrived, so a false frame still holds back the lines
after it. The owner preferred the header check and accepted the longer
header.

The cost: a frame holds at most 4 bytes less data, and pure-Perl mixed-mode
messages are about 5-8% slower. Bursts, lines, plain mode and XS showed no measurable change.

Revisit if: a false frame is reported in practice, or the pure-Perl cost
matters to a consumer.

## 2026-12-07 — A dead writer is reported, not fatal

**Ruling: a writer that stops partway through a message produces one error
for that message, and the reader keeps going. `read_message` croaks with a
plain string, and callers wrap it in `eval` to keep reading from other writers.
`get_line_burst_or_data` returns `('error', \%info)` instead of dying, where
`%info` holds the pid, tid, parts expected and received, bytes received, the
partial bytes, and the reason. `eof()` is false while errors are unreported.**

A fatal error lets one bad writer stop every writer's messages, and a silent
drop hides data loss. Parts are written atomically, so after a dead writer the
stream is still aligned and reading on is safe. Rejected: croak and mark the
pipe invalid (the old mixed-mode behavior), silent undef (the old plain-mode
behavior), and an exception object for the croak.

Errors are detected at EOF, when a writer starts a new message with one still
pending, when parts arrive with no first part (a continuation flag on every
part but the first tells them apart), and, opt-in, by `partial_timeout`.

Revisit if: callers need structured errors from `read_message`.

## 2026-12-07 — `partial_timeout` is opt-in and needs IO::Select

**Ruling: a reader option `partial_timeout => $seconds` reports a pending
partial message as an error once the writer has had room to send the rest
(the reader drained the pipe or read `size()` bytes since its last part) and
the timeout has passed. It requires `use_io_select` to be in effect and
croaks otherwise. It works for blocking readers by bounding the select wait.**

Opt-in because a non-blocking writer may legitimately leave parts queued until
it next flushes, and a timeout would call it dead. IO::Select is required
because a blocking `sysread` cannot be woken without `alarm`, which belongs to
the caller.

Revisit if: false positives show up in practice, or Windows needs it.

## 2026-12-07 — Only plain-mode misalignment is sticky

**Ruling: the only error that leaves the pipe permanently invalid is a plain
mode header with an impossible size (more than `PIPE_BUF - 16`), which means
the stream is misaligned with no way to resync. Truncation at EOF and OS read
errors are reported without marking the pipe invalid.**

Errors at EOF have nothing after them to protect, and OS errors repeat by
themselves. Mixed mode can resync on the next frame start, so an impossible
frame length there is treated as line text.

Revisit if: a new error case appears that leaves the stream misaligned.

## 2026-12-07 — Queued output belongs to the process and thread that queued it

**Ruling: a forked child or cloned thread drops a writer's inherited output
queue instead of sending it, and never flushes it from `DESTROY`.**

Sending it duplicated the parent's parts under the parent's pid and could
hang the child on exit. The parent still holds those frames and sends them.

Revisit if: a caller needs a child to finish sending the parent's output.

## 2026-12-07 — `resize()` croaks on out-of-range sizes instead of clamping

**Ruling: `resize()` croaks unless the size is a positive integer no larger
than 2**31-1. It does not clamp to `max_size()`. `resize_or_max()` does.**

The kernel takes an `int`, so larger values wrapped and shrank the pipe while
reporting success. Clamping was rejected because root may legally exceed
`pipe-max-size`.

Revisit if: the kernel interface changes.

## 2026-12-07 — `ABI_VERSION` stays 1 until the first XS release

**Ruling: `Atomic::Pipe::XS::ABI_VERSION` stays 1 through development and is
frozen at the first release. After that, any change to the shared hash keys,
callbacks or wire format bumps it.**

No XS release exists, so no installed copy has the old contract.

Revisit if: an XS release happens before this work lands.

## 2026-12-06 — Constructors reject unknown options

**Ruling: every constructor croaks on an unknown option, naming the valid
ones. `read_blocking` and `write_blocking` are accepted and set the handle's
blocking mode (amended 2026-12-07); `pair()` applies each to the matching
end.**

Unknown keys used to be stored silently, so a typo or a removed option did
nothing. The blocking options used to be stored without setting
`O_NONBLOCK`, and the owner chose to make them work rather than reject them.

Revisit if: an option is added.

## 2026-12-06 — Delimiters are fixed single bytes

**Ruling: mixed data mode uses fixed delimiters: `\x0E` starts every frame,
`\x10` marks a message part, and `\x11` marks a burst. Constructors croak on
`burst_prefix`, `burst_postfix`, and `message_key`.**

Configurable and multi-byte delimiters needed the reader to hold back a
possible partial prefix across reads. Nobody used them outside this
project's tests.

Revisit if: a consumer needs a different frame marker.

## 2026-12-06 — Mixed-mode frames carry their length, not an end marker

Amended 2026-12-22: each frame also carries a 4-byte check after its length or
header. See "Mixed-mode frames carry a 4-byte header check".

**Ruling: a mixed-mode burst is `\x0E \x11 <2-byte length> <data>`, and a
message part is `\x0E \x10 <16-byte header> <chunk>`. Neither has an end
marker. A burst holds at most 65535 bytes of data even where `PIPE_BUF`
allows more. On a larger `PIPE_BUF` the writer caps bursts at 65535 bytes
rather than croaking. If the byte after `\x0E` is not a frame type, the
`\x0E` is line text.**

Bursts used to end at the next `\x0F`, so binary data could end a burst
early. Plain-mode bursts stay raw bytes with no framing, for readers that
are not Atomic::Pipe.

Revisit if: bursts need to exceed 65535 bytes.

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

## 2026-12-06 — Writes always go through the output queue

**Ruling: the pure-Perl `write_message()` and `write_burst()` queue every part
and send it from `flush()`. No shortcut that writes directly when the queue
is empty.**

A direct-write path measured 24-29% faster for small pure-Perl writes, but a
signal handler that dies during the write would drop a single-part message,
and a handler's own message could arrive before the interrupted one. The
queue is what keeps writes safe under signals (see `t/write_interrupted.t` and
`t/flush_reentrant.t`). XS is the fast path. XS does write directly when the queue is empty, and
queues the current and remaining parts when a write blocks, is interrupted,
or a signal arrives between writes, which keeps the same guarantees.

Revisit if: a direct path can keep both guarantees.

## 2026-12-06 — Concurrent writers never interleave or break messages

**Ruling: every change must keep the core contract. Several writers on one
pipe can send messages (including multi-part ones) and bursts at the same
time, in plain and mixed mode, and the reader gets each message and burst
whole and correctly reassembled.**

Stated by the owner when approving the reader restructure (the eof() change
with exactly a header buffered at EOF, and dropping `state{key}`). Shared
tests exercise it with several concurrent writers, multi-part and UTF-8
messages, bursts, and small read sizes, on both backends. Printed lines are
not part of the contract: they stay whole only as far as a single small
write(2) is atomic.

Revisit if: never without the owner. This is the module's purpose.

## 2026-12-06 — PP stringifies object payloads

**Ruling: the pure-Perl writers stringify a reference before checking it for
UTF-8, so an object with overloaded stringification is sent as its string,
matching XS.**

The complexity auditor flagged this as support nobody asked for. The owner
kept it: it costs nothing measurable and keeps the backends identical.

Revisit if: it shows up as a measurable cost.

## 2026-12-06 — Mixing Atomic::Pipe versions is unsupported

**Ruling: both ends of a pipe are expected to run the same Atomic::Pipe
version. Mixing versions is documented as unsupported and may break, and
wire-format changes need not stay readable by older versions.**

Raised when review found that the UTF-8 flag makes a 0.033 reader lose the
rest of the stream on upgraded-ASCII strings that 0.033 writers sent fine.
Rejected: flagging only non-ASCII strings to keep that working.

Revisit if: a real deployment needs mixed versions, such as a rolling
upgrade of long-running processes.

## 2026-12-06 — UTF-8 strings: send stored bytes, flag messages

**Ruling: `write_message()` and `write_burst()` send a string's stored bytes as
they are, with no conversion and no wide-character check. A message whose
string was stored as UTF-8 sets bit 30 (`0x40000000`) of every part's size
field, and the reader marks the reassembled message as UTF-8 again, so it
comes back `eq` to what was sent. Bursts have no header and carry no flag. The
reader gets bytes and decodes them itself.**

Rejected: dying on UTF-8 strings (the owner does not want messages to fail on
them), and a marker byte for UTF-8 bursts (a burst format change with no
known need). The flag is set for every string stored as UTF-8, ASCII
included, so an older reader breaks on text that older writers sent fine.
That is accepted, see "Mixing Atomic::Pipe versions is unsupported".

Revisit if: someone needs bursts to round-trip text strings without decoding.

## 2026-12-06 — IPC-Manager may break, DBIx-QuickORM may not

**Ruling: IPC-Manager is deprecated. Changes may break it, and no complexity
is added to keep it working. DBIx-QuickORM must keep working, and patching it
is acceptable.**

IPC-Manager reads the reader's internal `{state}` hashes. DBIx-QuickORM uses
only the public API.

Revisit if: the owner revives IPC-Manager.

## 2026-12-06 — PP and XS dists version independently

**Ruling: `Atomic-Pipe` and `Atomic-Pipe-XS` carry independent version numbers.
Each XS release requires `Atomic::Pipe >=` the PP version current when that XS
release is made. `ABI_VERSION` guards the runtime pairing. PP tags stay
`v%V`, XS tags are `XS-v%V`.**

Lockstep was rejected because every PP-only fix would force an XS release.
The minimum-version pin keeps the shared tests shipped in an XS tarball from
running against an older PP than they were written for.

Revisit if: releasing becomes error-prone because the pin is forgotten, or
shared tests fail on CPAN Testers from skew anyway.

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

## 2026-12-06 — PP changes stay small and serve the XS work

**Ruling: the pure-Perl implementation changes only to load and hand off to
the XS backend, to fix real bugs, and for refactors that simplify the PP code
and make the XS easier.**

No modernising or unrelated cleanup of the PP code as part of the XS work. Bug
fixes land as their own commits.

Revisit if: a refactor would grow the PP code or add a layer only the XS
backend uses. Raise that with the owner first.

## 2026-12-06 — Minimum perl is 5.14 for both dists

**Ruling: `Atomic-Pipe` and `Atomic-Pipe-XS` require perl 5.014.**

Was 5.010. The owner wants to avoid 5.10's known quirks. 5.14 matches
`DBIx-QuickORM`, the only reverse dependency MetaCPAN lists for `Atomic-Pipe`.
The Lyon Amendment to the Lancaster Consensus (PTS 2023) lets toolchain dists
require any perl at least ten years old, so 5.24 is the ceiling as of 2026-12.
`Atomic-Pipe` is not in the toolchain set it defines.

Revisit if: version-specific perl problems show up. The owner has approved
raising to 5.24 in that case.
