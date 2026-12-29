# NAME

Atomic::Pipe - Send atomic messages from multiple writers across a POSIX pipe.

# DESCRIPTION

If several processes or threads write to one pipe, their writes can arrive
mixed together, with one message cut into pieces by another. Atomic::Pipe
lets many writers send messages of any size down one pipe, and the reader
gets each message whole.

POSIX makes a write to a pipe atomic when it is no larger than `PIPE_BUF`
bytes (4096 on Linux). Data from other writers cannot end up in the middle of
such a write (see [pipe(7)](https://man7.org/linux/man-pages/man7/pipe.7.html)).
Atomic::Pipe splits each message into parts that fit, sends each part in one
write, and reassembles the parts on the reader. ["WIRE FORMAT"](#wire-format) shows the
bytes it sends.

Messages from one process or thread arrive in the order they were sent.
Messages from different writers can arrive in any order.

**NOTES:**

1. After a fork, call `close()` on the unused end in each process. The reader
reaches EOF only once every copy of the write handle is closed, including the
copy in the reading process. A writer finds out that the reader is gone only
once every copy of the read handle is closed.
2. Use only one reader for each pipe. If two objects or two processes read from
the same pipe, each of them gets only part of the data, and messages can be
lost or damaged.
3. You can send text in a message without encoding it, and the reader returns an
equal string. Printed lines and bursts (see `write_burst()`) arrive as bytes.
Encode text before you send it that way, and decode it on the reader.
4. To encode everything that you print in ["MIXED DATA MODE"](#mixed-data-mode), put a layer such
as `:utf8` on the handle that you print to. Do not put a layer on the handles
returned by `rh()` and `wh()`. From perl 5.30 on, reads and writes on such a
handle can die.
5. Both ends of a pipe must run the same version of Atomic::Pipe. Mixing
versions is not supported and can lose messages.
6. On Windows, Atomic::Pipe needs [Win32::API](https://metacpan.org/pod/Win32%3A%3AAPI) and [Win32API::File](https://metacpan.org/pod/Win32API%3A%3AFile).
7. On GNU/Hurd, messages and bursts from several writers to one named FIFO can
arrive mixed together when the FIFO is nearly full. Unnamed pipes keep them
whole. Each time an unnamed pipe fills, a blocking writer waits about 20 ms
before it tries again. A writer that outpaces its reader is therefore slower
on Hurd than on other systems.

# XS ENHANCEMENTS

If you need more speed, install [Atomic::Pipe::XS](https://metacpan.org/pod/Atomic%3A%3APipe%3A%3AXS). Atomic::Pipe then uses it
automatically, with the same API and the same bytes on the pipe.
`Atomic::Pipe->BACKEND` returns `'XS'` if it is in use, and `'PP'` if
not.

In these cases Atomic::Pipe uses its pure-Perl code instead, without a
warning:

- The platform is Windows.
- The `ATOMIC_PIPE_NO_XS` environment variable was true when Atomic::Pipe was loaded.
- Atomic::Pipe::XS fails to load, or its version does not fit this version of Atomic::Pipe. To fix that, install the latest version of both.

These numbers come from one writer process and one reader on Linux, perl
5.44, with a 64 KB pipe. Each number is the median of three runs.

    Operation             Pure Perl         XS                Speedup
    message, 100 bytes    444,000/s         3,410,000/s       7.7x
    message, 16 KB        141,000/s         384,000/s         2.7x
    message, 1.6 MB       1,210/s           4,480/s           3.7x
    mixed, 100 B message  441,000/s         3,380,000/s       7.7x
    mixed, 100 B burst    480,000/s         4,400,000/s       9.2x
    mixed, 80 B line      2,100,000/s       5,780,000/s       2.7x

# SYNOPSIS

    use Atomic::Pipe;

    my ($r, $w) = Atomic::Pipe->pair;

    # Start three writers.
    for my $n (1 .. 3) {
        my $pid = fork // die "Could not fork: $!";
        next if $pid;

        $r->close;
        $w->write_message("Hello from writer $n");
        exit 0;
    }

    # Close this copy of the writer, or the loop below never ends.
    $w->close;

    # Each read waits for a message. Once every writer has closed the pipe,
    # it returns undef.
    while (defined(my $msg = $r->read_message)) {
        print "$msg\n";
    }

To read and write without waiting, turn blocking off:

    # If no message is ready, $msg is undef.
    $r->blocking(0);
    my $msg = $r->read_message;

    # A non-blocking writer uses a queue. Later writes and flush() send what
    # is queued. Destroying the writer blocks until the queue is sent.
    $w->blocking(0);
    $w->write_message("Hello");

To read what a process prints as well as its messages, see
["MIXED DATA MODE"](#mixed-data-mode). To wait for several pipes at once, see `rh()`.

# MIXED DATA MODE

Use mixed data mode to read the printed output of a process and its messages
from the same pipe. The process prints to a copy of the write handle, which
can replace its STDOUT or STDERR, and sends messages with the writer. On the
reader, `get_line_burst_or_data()` returns the next printed line, message, or
burst. A burst is a short string that is sent in one atomic write (see
`write_burst()`).

    use Atomic::Pipe;

    my ($r, $w) = Atomic::Pipe->pair(
        mixed_data_mode => 1,
        read_blocking   => 1,
    );

    my $pid = fork // die "Could not fork: $!";
    if (!$pid) {
        $r->close;

        # Everything that this process prints now goes to the pipe.
        open(STDOUT, '>&', $w->wh) or die "Could not redirect STDOUT: $!";

        # Send each print at once, so it stays in order with the messages.
        STDOUT->autoflush(1);

        print "A line\n";
        $w->write_message("A message");
        system('echo', 'A line from another program');
        exit 0;
    }

    # Close this copy of the writer, or the loop below never ends.
    $w->close;

    while (my ($type, $got) = $r->get_line_burst_or_data) {
        print "Printed: $got"   if $type eq 'line';
        print "Message: $got\n" if $type eq 'message';
        warn "Lost a message: $got->{reason}\n" if $type eq 'error';
    }

A burst or a message can arrive in the middle of a printed line. The reader
then returns the burst or the message first, and the whole line after it. In
this example the reader does not block, which is the default in mixed data
mode:

    my ($r, $w) = Atomic::Pipe->pair(mixed_data_mode => 1);

    open(STDOUT, '>&', $w->wh) or die "Could not redirect STDOUT: $!";
    STDOUT->autoflush(1);

    print "Start a line ..."; # Note no "\n"

    # A burst may hold any bytes, including newlines. The reader gets it whole.
    $w->write_burst("This is a burst message\n\n\n");
    $w->write_message("some message data");

    print "... Finish the line we started earlier\n";

    my ($type, $got) = $r->get_line_burst_or_data;
    # Type: 'burst'
    # Got:  "This is a burst message\n\n\n"

    ($type, $got) = $r->get_line_burst_or_data;
    # Type: 'message'
    # Got:  "some message data"

    ($type, $got) = $r->get_line_burst_or_data;
    # Type: 'line'
    # Got:  "Start a line ...... Finish the line we started earlier\n"

    # Nothing is left, so this returns an empty list.
    ($type, $got) = $r->get_line_burst_or_data;
    # Type: undef
    # Got:  undef

To turn on mixed data mode after construction, call `set_mixed_data_mode()`
on both ends.

**NOTES:**

1. Only messages and bursts are protected from mixing. If several processes print
to the pipe, turn on autoflush and print each line with a single `print`.
Lines that are longer than `PIPE_BUF` bytes can still mix.
2. Printed text can hold any bytes. Printed binary data is very unlikely to be
mistaken for a message or a burst (see ["WIRE FORMAT"](#wire-format)).

# LOST MESSAGES

If a writer stops partway through a message, only that message is lost. What
the reader sees depends on how it reads:

- If you use `read_message()`, it croaks once for the lost message. Catch that error to keep reading the other writers (see the loop under `read_message()`).
- If you use `get_line_burst_or_data()`, it returns `('error', \%info)` instead of croaking.

`eof()` stays false until every lost message has been reported.

`%info` holds:

- pid, tid - The writer's process and thread ids. They are undef for a burst.
- reason - One of the reasons below.
- parts\_expected - How many parts the message has. It is undef for a burst, or if the first part of the message did not arrive whole.
- parts\_received - How many parts arrived.
- bytes\_received - How many data bytes arrived.
- partial - The data bytes that arrived, as bytes.

The reasons:

- `"the pipe closed before the message finished"` - Every writer closed while the message was incomplete.
- `"the writer started another message before finishing this one"` - The same process and thread sent the first part of a new message.
- `"the first part never arrived"` - Later parts arrived without the first.
- `"a part of the message is missing or repeated"` - A part of the message was skipped or sent twice. Later parts of that message are then reported with `"the first part never arrived"`.
- `"the pipe closed partway through a message part"` - The pipe reached EOF in the middle of a part. Only a broken writer causes this.
- `"the pipe closed partway through a burst"` - The pipe reached EOF after a burst's header arrived but before all of its data, in mixed data mode.
- `"timed out waiting for the rest of the message"` - The timeout set with `partial_timeout()` passed.

While other writers keep the pipe open, the reader does not notice a lost
message at once. It reports the message when the pipe closes, or when the same
process and thread sends another message. To get the report sooner, set
`partial_timeout()`.

# SIGNAL HANDLERS

When a signal handler returns, the interrupted read or write goes on.

- A handler can write through the same object as the main program, and every message arrives whole. Do not write through a second object for the same pipe, such as a clone, because messages can be lost.
- Do not read through one object in both a handler and the main program, because messages can be lost or damaged. Set a flag in the handler instead, and read in the main program.
- Do not use `die` in a handler to stop a read, for example with `alarm()`, because messages can be lost. Make the reader non-blocking instead, and wait with `can_read()` from [IO::Select](https://metacpan.org/pod/IO%3A%3ASelect) (see `rh()`). `can_read()` returns when a signal arrives, and you can give it a timeout.
- Do not use `die` in a handler to stop a write. The message can be lost, or a later write or `flush()` can still send it, and you cannot tell which. If you then write it again, the reader can get it twice. Make the writer non-blocking instead (see `blocking()`), so that a write does not wait.

# ATTRIBUTES AND METHODS

## CLASS METHODS

- $bytes = Atomic::Pipe->PIPE\_BUF

    Returns the most bytes one write to a pipe can send atomically, or 512 if
    POSIX does not report it.

- $name = Atomic::Pipe->BACKEND

    Returns `'XS'` if [Atomic::Pipe::XS](https://metacpan.org/pod/Atomic%3A%3APipe%3A%3AXS) is in use, and `'PP'` if not.
    ["XS ENHANCEMENTS"](#xs-enhancements) lists the cases where the pure-Perl code is used.

- $bool = Atomic::Pipe->HAVE\_IO\_SELECT

    Returns 1 if [IO::Select](https://metacpan.org/pod/IO%3A%3ASelect) is installed, and 0 otherwise. `partial_timeout()`
    works only with IO::Select.

- ($r, $w) = Atomic::Pipe->pair
- ($r, $w) = Atomic::Pipe->pair(%params)

    Creates a pipe and returns a reader and a writer for it.

    **Arguments:**

    - max\_read => $bytes - Optional: Limits how much one `get_line_burst_or_data()` call reads on a non-blocking reader, see `max_read()`. The default is 131072.
    - mixed\_data\_mode => $bool - Optional: When true, printed lines can share the pipe with messages and bursts, see ["MIXED DATA MODE"](#mixed-data-mode). The default is off.
    - partial\_timeout => $seconds - Optional: Reports a message as lost if the rest of it does not arrive in time, see `partial_timeout()`. The default is no timeout.
    - read\_blocking => $bool - Optional: When true, reading waits for data. When false, reading returns at once. The default is 1, or 0 in mixed data mode.
    - read\_size => $bytes - Optional: Sets how many bytes the reader tries to read at a time. The default is 65536 on most systems.
    - use\_io\_select => $bool - Optional: When true, the reader waits for data with [IO::Select](https://metacpan.org/pod/IO%3A%3ASelect), see `use_io_select()`. The default is 1 if IO::Select is installed, except on Windows. Croaks if true and IO::Select is not installed.
    - write\_blocking => $bool - Optional: When true, writing waits until the pipe has room. When false, writing queues what does not fit. The default is 1.

    Every constructor takes these options, and croaks if given any other option. A
    writer ignores `partial_timeout` and `read_blocking`, and a reader ignores
    `write_blocking`. To change an option later, call the method with the same
    name. To turn on mixed data mode later, call `set_mixed_data_mode()`.

- $p = Atomic::Pipe->new
- $p = Atomic::Pipe->new(%params)

    Returns one object that holds both ends of a new pipe. Most code should call
    `pair()` instead. To split the object into a reader and a writer, see
    ["SPLITTING THE PIPE INTO READER AND WRITER"](#splitting-the-pipe-into-reader-and-writer).

    **NOTES:**

    1. Until you split the object, reading from it never reaches EOF, because the
    object holds a write handle itself.
    2. Split the object before you write more than the pipe holds. While the object is
    the only reader, nothing makes room in the pipe. The program then waits
    forever, in the write, in `close()`, or when it ends.

- $r = Atomic::Pipe->read\_fifo($FIFO\_PATH, %params)
- $w = Atomic::Pipe->write\_fifo($FIFO\_PATH, %params)

    Open an existing FIFO (named pipe) and return a reader or a writer. Both croak
    if `$FIFO_PATH` is not a FIFO. To create a FIFO, call `mkfifo()` from
    [POSIX](https://metacpan.org/pod/POSIX).

    **NOTES:**

    1. A reader from `read_fifo()` never reaches EOF, because it holds a write handle
    itself. Once all writers are gone, a blocking read waits forever. Send your
    own "done" message, or use a non-blocking reader with your own exit condition.
    2. `write_fifo()` blocks until some process has the FIFO open for reading.

- $p = Atomic::Pipe->from\_fh($fh, %params)
- $p = Atomic::Pipe->from\_fh($mode, $fh, %params)

    Returns a reader or a writer for `$fh`. Croaks if `$fh` is not a pipe.
    Closing the object does not close `$fh`, so close both when you are done.

    On Linux you can leave out `$mode`. You then get a reader for a read handle or
    a writer for a write handle, on a duplicate of the handle. Pass `$mode` on
    other platforms. On some of them, such as FreeBSD and Solaris, `from_fh()`
    croaks without it.

    Valid modes:

    - '<&'

        Returns a reader on a duplicate of the handle.

    - '<&='

        Returns a reader that uses the same file descriptor.

    - '>&'

        Returns a writer on a duplicate of the handle.

    - '>&='

        Returns a writer that uses the same file descriptor.

- $p = Atomic::Pipe->from\_fd($mode, $fd, %params)

    Returns a reader or a writer for file descriptor number `$fd`. Croaks if
    `$fd` is not a pipe. `$mode` is required. The valid modes are listed under
    `from_fh()`.

## OBJECT METHODS

### PRIMARY INTERFACE

- $parts = $w->write\_message($msg)

    Sends `$msg`, a string of any length. An empty string is a valid message. To
    send a data structure, serialize it first, for example with [JSON::PP](https://metacpan.org/pod/JSON%3A%3APP).
    Returns the number of atomic parts that the message was split into, which is
    always 1 or more.

    A non-blocking writer can return before everything is sent. Later writes and
    `flush()` send the rest, and `pending_output()` tells you whether anything
    is left.

    Croaks if `$msg` is undefined, if this object has no open write handle, or if
    the reader is gone (see the notes).

    **NOTES:**

    1. If the reader is gone, sending raises `SIGPIPE`, which kills the process by
    default. Sending includes `flush()`, `close()`, and destroying a writer that
    still has queued output.
    2. To get an error instead, set `$SIG{PIPE} = 'IGNORE'`. The call then croaks
    with `"Disconnected pipe"`, and so does every later `write_message()` and
    `write_burst()` on this object. When a writer is destroyed, you get a warning
    instead of an error.

- $msg = $r->read\_message
- $info = $r->read\_message(debug => 1)

    Returns the next message. A blocking reader waits until a message arrives, and
    returns undef once every writer has closed the pipe. A non-blocking reader
    returns undef when no whole message is ready. Call `eof()` to find out
    whether more can arrive.

    A message can be an empty string or `"0"`, so test the result with
    `defined()`. In list context you get an empty list instead of undef.

    **Arguments:**

    - debug => $bool - Optional: Return a hashref instead: `{message => $msg, parts => [...], pid => $pid, tid => $tid}`. `parts` lists the part ids received, in order, such as `[2, 1, 0]`. `pid` and `tid` are the writer's process and thread ids (`tid` is 0 if threads are not loaded).

    **NOTES:**

    1. In mixed data mode this croaks with `"read_message cannot be used in
    mixed_data_mode"`. Use `get_line_burst_or_data()` instead.
    2. If a message cannot be completed, this croaks once. The next call carries on
    with the other writers' messages. To keep reading, catch that error. Rethrow
    any other error, because every later call can throw it again. For a blocking
    reader, the loop looks like this:

            while (1) {
                my $msg = eval { $r->read_message };

                if (my $error = $@) {
                    die $error unless $error =~ m/^Lost a message/;
                    warn $error;
                    next;
                }

                # Every writer has closed the pipe.
                last unless defined $msg;

                ...
            }

        The error reads `"Lost a message from pid PID tid TID: REASON (got N of M
        parts)"`. If the number of parts is unknown, it ends with `"(got N bytes)"`
        instead. If the writer is unknown, it starts with `"Lost a message from an
        unknown writer"`. The reasons are listed under ["LOST MESSAGES"](#lost-messages).

    3. Send only messages through a plain pipe. After a print or a burst, the reader
    cannot tell where the next message starts. Reads then usually throw
    `"Pipe is in an invalid state '...'"`. Once that happens, every later read
    throws the same error, and so do `eof()` and `fill_buffer()`. To print to
    the pipe as well, use ["MIXED DATA MODE"](#mixed-data-mode).
    4. If reading fails with an error such as `"Bad file descriptor"`, this croaks
    with `"Could not read from the pipe: ..."`.

- $bool = $p->blocking
- $p->blocking($bool)

    Returns 1 if the object waits when it reads or writes, and 0 if it does not. A
    blocking reader waits for data. A blocking writer waits until the pipe has
    room. When given a value, this sets the mode first. The default is 1, except
    for a reader in mixed data mode, where it is 0.

    If a signal handler returns, the wait goes on (see ["SIGNAL HANDLERS"](#signal-handlers)).

    A non-blocking writer sends what the pipe takes and queues the rest. Later
    writes and `flush()` send what is queued. Destroying the writer blocks until
    the queue is sent.

    **NOTES:**

    1. On an object with both handles, setting the blocking mode changes both ends.
    To change one end, call `read_blocking()` or `write_blocking()`. If the two
    ends differ, `blocking()` returns undef.
    2. Queued output belongs to the process and thread that queued it. A forked
    child or a new thread inherits the queue but never sends it. The child drops
    the queue on its first write or `flush()`, or when the object is destroyed.
    The original process or thread sends it.

- $bool = $r->read\_blocking
- $r->read\_blocking($bool)

    Returns 1 if reading waits for data, and 0 if it does not. When given a value,
    it sets the mode first. The default is 1, or 0 in mixed data mode. Croaks with
    `"Not a reader"` if the object is only a writer.

- $bool = $w->write\_blocking
- $w->write\_blocking($bool)

    Returns 1 if writing waits until the pipe has room, and 0 if it queues what
    does not fit. When given a value, it sets the mode first. The default is 1.
    Croaks with `"Not a writer"` if the object is only a reader.

- $bool = $p->pending\_output

    Returns 1 if output is queued and not yet sent, and 0 otherwise.

- $w->flush()
- $w->flush(blocking => 1)

    Sends queued output. A non-blocking writer sends what fits and leaves the
    rest queued. If nothing is queued, it does nothing.

    **Arguments:**

    - blocking => $bool - Optional: If true, wait until everything is sent. The writer's blocking mode does not change.

- $bool = $r->eof()

    Returns 1 once every writer has closed the pipe and you have read everything
    in it, and 0 before that. When a non-blocking read returns nothing, call this
    to find out whether more can arrive.

    On a blocking reader, `eof()` waits until data arrives or every writer closes
    the pipe. If the reader already has data that you have not read, `eof()`
    returns 0 at once.

    `eof()` also returns 0 until every lost message has been reported (see
    ["LOST MESSAGES"](#lost-messages)). It throws if the pipe is in an invalid state (see
    `read_message()`).

- $p->close()

    Closes this end of the pipe, or both ends if the object has not been split.
    Before closing the write handle, it sends any output queued by non-blocking
    writes and blocks until that is sent.

    If the reader is gone, sending that output fails (see `write_message()`). The
    handles are closed even if `close()` croaks. If an earlier write has already
    failed, `close()` sends nothing and does not croak.

- $undef\_or\_bytes = $p->fits\_in\_burst($data)

    Returns undef if `$data` does not fit in one burst. Otherwise it returns the
    number of bytes the burst would write. In mixed data mode, that number
    includes the 8 bytes of framing. On a plain pipe, an empty string returns 0,
    so test the result with `defined()`.

- $undef\_or\_true = $w->write\_burst($data)

    Sends a short string in one atomic write. Use it on a plain pipe if the reader
    is not Atomic::Pipe, or in mixed data mode, where `get_line_burst_or_data()`
    returns the string with the type `'burst'`.

    Returns 1, even if a non-blocking writer only queued the data. If `$data` is
    too long for one atomic write, it sends nothing and returns undef. The limit
    is `PIPE_BUF` bytes on a plain pipe. In mixed data mode it is `PIPE_BUF - 8`
    bytes, and never more than 65535.

    Croaks if `$data` is undefined, if this object has no open write handle, or
    if the reader is gone (see `write_message()`).

    **NOTES:**

    1. On a plain pipe the bytes are sent as they are, with no header. Do not call
    `read_message()` on a plain pipe that carries bursts.
    2. The reader gets bytes. If `$data` is text, encode it first, for example with
    `encode_utf8()` from [Encode](https://metacpan.org/pod/Encode), and decode it on the reader.

- $fh = $p->rh

    Returns the read handle, or undef if this object is only a writer. Use it to
    wait for data with `select()`, on one pipe or on several:

        use IO::Select;

        $r->blocking(0);
        my $select = IO::Select->new($r->rh);

        until ($r->eof) {
            # One read can take several messages out of the pipe, and select()
            # reports only data that is still in it. Read until nothing is left,
            # then wait.
            while (defined(my $msg = $r->read_message)) {
                ...
            }

            $select->can_read;
        }

    On Windows `select()` works only on sockets, so it cannot wait for a pipe.

- $fh = $p->wh

    Returns the write handle, or undef if this object is only a reader.

- $bytes = $p->read\_size()
- $p->read\_size($bytes)

    Returns how many bytes the reader tries to read at a time. Most code never
    needs to change it. When given a value, it sets the size first. The default is
    65536 on most systems. Setting 0 or undef restores the default.

- $bytes = $p->max\_read
- $p->max\_read($bytes)

    Limits how much one `get_line_burst_or_data()` call reads, so a fast writer
    cannot keep a non-blocking reader in the call. When given a value, it sets the
    limit first. The default is 131072. Setting undef restores the default, and
    setting 0 removes the limit.

    **NOTES:**

    1. A blocking reader ignores the limit.
    2. A call can go over the limit by up to `read_size()` bytes.

- $bool = $p->use\_io\_select
- $p->use\_io\_select($bool)

    Returns 1 if the reader waits for data with [IO::Select](https://metacpan.org/pod/IO%3A%3ASelect), and 0 if it does
    not. Most code never needs to change it. The default is 1 if IO::Select is
    installed, except on Windows.

    When given a value, it sets the value first. Croaks if you turn it on and
    IO::Select is not installed, or if you turn it off while `partial_timeout()`
    is set.

    **NOTES:**

    1. Leave it on if the handle itself may be non-blocking, for example because you
    changed the blocking mode of a clone. With it off, reading from such a handle
    returns nothing when the pipe is empty, even if this reader is set to block.

- $seconds = $r->partial\_timeout
- $r->partial\_timeout($seconds)

    A timeout lets the reader detect an incomplete message earlier than EOF. If
    the rest of a message does not arrive in time, the message is reported as lost
    (see ["LOST MESSAGES"](#lost-messages)). A blocking reader then stops waiting and reports it.

    Returns the timeout, or undef when none is set, which is the default. When
    given a value, it sets the timeout. When given undef, it turns the timeout
    off. `$seconds` must be a positive number, and can be a fraction.

    The timeout only applies when the writer has had plenty of time and buffer
    room to send the rest of the message. If the reader falls behind, it first
    reads what is already in the pipe, so the report can come later than
    `$seconds`.

    **NOTES:**

    1. A timeout needs `use_io_select()`. Croaks if you set a timeout while that is
    off. Timeouts are not available on Windows.
    2. A non-blocking writer leaves parts queued until it next writes or calls
    `flush()`. If that can take longer than the timeout, the reader reports the
    message as lost, and its remaining parts as lost when they arrive.
    3. A non-blocking reader reports a lost message only when you read. If you wait
    for data with `can_read()` (see `rh()`), give that call a timeout too.

- $bytes = $p->fill\_buffer

    Reads once from the pipe into the internal buffer and returns the number of
    bytes read, or 0 if it read nothing. Use it to drain the pipe, so writers do
    not block, without processing the data yet. Other methods call it as needed,
    so most code never calls it.

    On a blocking reader it waits for data. It returns 0 only at EOF, or when the
    timeout set with `partial_timeout()` passes for a pending message.

### RESIZING THE PIPE BUFFER

With a larger pipe buffer, writers can send more before they have to wait for
the reader:

    $w->resize($w->max_size);

Resizing needs Linux and perl 5.22 or later. Elsewhere `size()`, `resize()`
and `resize_or_max()` do nothing and return undef (an empty list in list
context), and `max_size()` still returns a number.

**NOTES:**

1. Resizing does not change `PIPE_BUF`, so the largest atomic write stays the
same.

- $bytes = $p->size

    Returns the size of the pipe buffer in bytes.

- $bytes = $p->max\_size

    Returns the largest size the pipe buffer can be set to. On Linux it reads
    `/proc/sys/fs/pipe-max-size`. Where that cannot be read, it returns 1MB.

- $bytes = $p->resize($bytes)

    Asks to set the pipe buffer to `$bytes`. Returns the new size, which the
    kernel may round up, or undef if the kernel refuses. Croaks unless `$bytes`
    is a whole number from 1 to 2\*\*31-1.

- $bytes = $p->resize\_or\_max($bytes)

    Asks to set the pipe buffer to `$bytes`, or to `max_size()` if `$bytes` is
    larger than that. Returns the new size, or undef if the kernel refuses.

### SPLITTING THE PIPE INTO READER AND WRITER

An object from `new()` holds both ends of the pipe. After a fork, call
`reader()` in one process and `writer()` in the other, so that each process
keeps only one end:

    my $p = Atomic::Pipe->new;

    my $pid = fork // die "Could not fork: $!";
    if (!$pid) {
        $p->writer;
        $p->write_message("Hello from the child");
        exit 0;
    }

    $p->reader;
    my $msg = $p->read_message;

- $bool = $p->is\_reader

    Returns 1 if this object has only the read handle, and undef otherwise.

- $bool = $p->is\_writer

    Returns 1 if this object has only the write handle, and undef otherwise.

- $r = $p->clone\_reader
- $w = $p->clone\_writer

    Return a new reader or writer on a copy of the handle, with the settings of
    the original object. Both die if the object does not have that handle.

    **NOTES:**

    1. Read with only one of the two readers. If you read with both, messages can be
    lost or damaged. A clone does not get data that the original has already taken
    out of the pipe.
    2. Set the same blocking mode on the original and the clone, because their handles
    share one mode. Otherwise a writer that you set not to block can still block.
    3. Messages from the clone and the original carry the same process and thread
    id, so the reader cannot tell them apart. If one object still has queued
    output (see `pending_output()`) and you write a message with the other in
    the same thread, the reader reports the unfinished message as lost. Call
    `flush(blocking => 1)` on the first object before writing with the
    second. This applies to any two objects that write to one pipe from one
    thread.

- $p->reader

    Closes the write handle, so this object is only a reader. It first sends any
    output queued by non-blocking writes, and blocks until that is sent. Croaks if
    this object is already only a writer.

- $p->writer

    Closes the read handle, so this object is only a writer. Croaks if this
    object is already only a reader.

### MIXED DATA MODE METHODS

- $p->set\_mixed\_data\_mode

    Turns on mixed data mode. Call it on both ends of the pipe. On a reader it
    also turns off blocking. A writer keeps its blocking mode.

- ($type, $data) = $r->get\_line\_burst\_or\_data()
- ($type, $data) = $r->get\_line\_burst\_or\_data(peek\_line => 1)

    Returns the next printed line, burst, or message from the pipe.

    A reader in mixed data mode does not block by default, so this returns an
    empty list when nothing whole is ready. Call `eof()` to find out whether more
    can arrive. If you set the reader to block, it waits for data, and you get an
    empty list only once every writer has closed the pipe.

    A non-blocking reader also returns an empty list, or `'peek'` if you asked
    for it, once it has read `max_read()` bytes and still has nothing whole. The
    data read so far stays buffered, and the next call continues from there. The
    pipe may still hold data, so call again or wait with `select()` instead of
    sleeping.

    `$type` is `'line'`, `'burst'`, `'message'`, `'peek'`, or `'error'`.
    `$data` is the line, burst, or message. For `'error'`, it is a hashref
    that describes a message that cannot be completed (see ["LOST MESSAGES"](#lost-messages)).

    A line ends at `\n`, `\r\n`, or a lone `\r`. If the buffer ends with
    `\r`, the reader waits for the next byte, in case it is `\n`. At EOF, any
    unfinished line is returned as a line.

    Croaks with `"Not in mixed_data_mode"` on a plain pipe.

    **Arguments:**

    - peek\_line => $bool - Optional: When true, a non-blocking reader also returns a line that has not ended yet, such as a prompt, with the type `'peek'`. Later calls return the same line plus anything added since, until the line ends or the pipe reaches EOF. A blocking reader waits for the whole line instead. The default is off.

# COMPRESSION

Atomic::Pipe does not compress data. To shrink large payloads, compress them
yourself and send the result with `write_message()`:

    use Compress::Zstd qw/compress decompress/;

    # In the writer
    $w->write_message(compress($data));

    # In the reader
    my $copy = decompress($r->read_message);

On a local pipe compression does not make a stream faster. It helps only when
writers must not wait for a slow reader, because compressed messages take less
room in the pipe buffer.

# WIRE FORMAT

The format can change in any release.

A message is split into parts. Each part goes out in one write(2) of at most
`PIPE_BUF` bytes, so it arrives whole. A part is a 16-byte header and then
the data:

    pack('l2L2', $pid, $tid, $part_id, $size) . $data

- $pid - The writer's process id (signed 32-bit).
- $tid - The writer's thread id, or 0 if threads are not loaded (signed 32-bit).
- $part\_id - Counts down to 0, so a message in 3 parts sends ids 2, 1, and 0. Part 0 is always last, so the reader knows the message is complete.
- $size - The low 29 bits are the length of `$data`. Bit 30 (`0x40000000`) is set on every part of a message whose string was stored as UTF-8, and the reader then returns the message as a UTF-8 string. Bit 29 (`0x20000000`) is set on every part except the first, so the reader can tell when a writer stopped partway through a message.

The fields use the machine's native byte order. A part holds at most
`PIPE_BUF - 16` bytes of data (`PIPE_BUF - 22` in mixed data mode). An empty
message is one part with no data. Parts from different writers can arrive
interleaved. The reader puts them back together by process and thread id.

When you use a plain pipe instead of mixed data mode, a burst is sent as raw
bytes with no header, and it may not be longer than `PIPE_BUF`.

In mixed data mode every burst and message part is a frame. A frame starts
with the shift-out byte (`\x0E`) and a type byte, and a 4-byte check follows
the burst's length or the part's header:

    burst:        "\x0E\x11" . pack('nN', $size, $size ^ 0xA55A3CC3) . $data
    message part: "\x0E\x10" . $header . pack('N', unpack('%32N4', $header) ^ 0xA55A3CC3) . $data

`$size` is the length of `$data`. The check is always big-endian, and the
sum is taken over the header's four 32-bit words read as big-endian. Frames
carry their length and have no end marker, so bursts and messages may hold any
bytes. A burst frame must fit in `PIPE_BUF`, and its data is at most 65535
bytes.

The reader takes bytes for a frame only when the check matches and the length
fits in one atomic write, so printed binary data is very unlikely to be
mistaken for a frame. Bytes outside a frame are line text, and so is a
`\x0E` that does not start a frame.

# SOURCE

The source code repository for Atomic-Pipe can be found at
[https://github.com/exodist/Atomic-Pipe](https://github.com/exodist/Atomic-Pipe).

# MAINTAINERS

- Chad Granum <exodist7@gmail.com>

# AUTHORS

- Chad Granum <exodist7@gmail.com>

# COPYRIGHT

Copyright Chad Granum <exodist7@gmail.com>.

This program is free software; you can redistribute it and/or
modify it under the same terms as Perl itself.

See [https://dev.perl.org/licenses/](https://dev.perl.org/licenses/)
