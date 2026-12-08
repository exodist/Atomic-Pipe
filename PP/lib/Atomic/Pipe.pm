package Atomic::Pipe;
use strict;
use warnings;

our $VERSION = '0.034';

use IO::Handle();
use Fcntl();

BEGIN {
    if (eval { require IO::Select; 1 }) {
        *HAVE_IO_SELECT = sub() { 1 };
    }
    else {
        *HAVE_IO_SELECT = sub() { 0 };
    }
}

use Carp qw/croak confess/;
use Config qw/%Config/;
use List::Util qw/min/;
use Scalar::Util();

use Errno qw/EINTR EAGAIN EPIPE ENOTSOCK/;
my (%RETRY_ERRNO, %NONBLOCK_ERRNO);
BEGIN {
    %RETRY_ERRNO = (EINTR() => 1);
    $RETRY_ERRNO{Errno->ERESTART} = 1 if Errno->can('ERESTART');

    # EWOULDBLOCK == EAGAIN on most platforms, but POSIX allows them to differ.
    %NONBLOCK_ERRNO = (EAGAIN() => 1);
    $NONBLOCK_ERRNO{Errno->EWOULDBLOCK} = 1 if Errno->can('EWOULDBLOCK');
}

BEGIN {
    # POSIX says writes of 512 or less are atomic, but some platforms allow for
    # larger ones.
    require POSIX;
    if (POSIX->can('PIPE_BUF') && eval { POSIX::PIPE_BUF() }) {
        *PIPE_BUF = \&POSIX::PIPE_BUF;
    }
    else {
        *PIPE_BUF = sub() { 512 };
    }

    if (POSIX->can('SSIZE_MAX') && eval { POSIX::SSIZE_MAX() }) {
        *SSIZE_MAX = \&POSIX::SSIZE_MAX;
    }
    else {
        # POSIX guarantees SSIZE_MAX is at least 32767 (_POSIX_SSIZE_MAX).
        *SSIZE_MAX = sub() { 32767 };
    }

    {
        # Using the default pipe size as a read size is significantly faster
        # than a larger value on my test machine.
        my $read_size = min(SSIZE_MAX(), 65_536);
        *DEFAULT_READ_SIZE = sub() { $read_size };
    }

    my $can_thread = $Config{'useithreads'};

    $can_thread &&= !$INC{'Devel/Cover.pm'};

    if (!$can_thread) {
        *_get_tid = sub() { 0 };
    }
    elsif ($INC{'threads.pm'}) {
        *_get_tid = sub() { threads->tid() };
    }
    else {
        *_get_tid = sub() { $INC{'threads.pm'} ? threads->tid() : 0 };
    }

    if ($^O eq 'MSWin32') {
        local $@;
        eval { require Win32::API;     1 } or die "Atomic::Pipe on Windows requires Win32::API, please install it.\n$@";
        eval { require Win32API::File; 1 } or die "Atomic::Pipe on Windows requires Win32API::File, please install it.\n$@";
        *IS_WIN32 = sub() { 1 };
    }
    else {
        *IS_WIN32 = sub() { 0 };
    }

    # GNU/Hurd's blocking pipe writes are not atomic once the pipe is nearly
    # full, but a non-blocking send() is. See _write_burst().
    if ($^O eq 'gnu') {
        require Socket;
        my $flag = Socket::MSG_DONTWAIT();
        *IS_HURD      = sub() { 1 };
        *MSG_DONTWAIT = sub() { $flag };
    }
    else {
        *IS_HURD      = sub() { 0 };
        *MSG_DONTWAIT = sub() { 0 };
    }
}

use constant READ_SIZE      => 'read_size';
use constant RH             => 'rh';
use constant WH             => 'wh';
use constant EOF            => 'eof';
use constant STATE          => 'state';
use constant OUT_BUFFER     => 'out_buffer';
use constant OUT_OWNER      => 'out_owner';
use constant IN_BUFFER      => 'in_buffer';
use constant IN_BUFFER_SIZE => 'in_buffer_size';
use constant READ_BLOCKING  => 'read_blocking';
use constant WRITE_BLOCKING => 'write_blocking';
use constant MIXED_DATA_MODE => 'mixed_data_mode';
use constant MIXED_BUFFER   => 'mixed_buffer';
use constant INVALID_STATE  => 'invalid_state';
use constant HIT_EPIPE      => 'hit_epipe';
use constant USE_IO_SELECT  => 'use_io_select';
use constant PARTIAL_TIMEOUT => 'partial_timeout';
# Bit 30 of the 32-bit part size in a message header marks a message whose
# string was stored as UTF-8, so the reader can mark it again. Bit 29 marks
# every part of a message but the first, so the reader can tell a writer that
# stopped partway through one message and started another. Part sizes never
# exceed PIPE_BUF, so the high bits are free.
use constant SIZE_UTF8_FLAG => 0x40000000;
use constant SIZE_CONT_FLAG => 0x20000000;
use constant SIZE_MASK      => 0x1FFFFFFF;

# Mixed data mode frames. Each burst and message part starts with
# FRAME_START and a type byte. A burst follows that with a 2-byte length,
# so it holds at most MAX_BURST bytes. A message part follows it with its
# 16-byte header. Both then carry a 4-byte check of that length or header, so
# printed binary that happens to hold FRAME_START and a type byte is not
# taken for a frame. Neither has an end marker.
use constant FRAME_START   => "\x0E";    # Shift out
use constant FRAME_MESSAGE => "\x10";    # Data link escape
use constant FRAME_BURST   => "\x11";    # Device control 1
use constant MAX_BURST     => 0xFFFF;
use constant FRAME_CHECK   => 0xA55A3CC3;
use constant BURST_HEAD    => 8;     # FRAME_START, type, length, check
use constant MESSAGE_HEAD  => 22;    # FRAME_START, type, header, check

my $psize = 16;    # pack('l2L2'): pid, tid, part id, size
my $dsize = PIPE_BUF - $psize;

sub wh  { shift->{+WH} }
sub rh  { shift->{+RH} }

sub throw_invalid {
    my $self = shift;
    $self->{+INVALID_STATE} //= @_ ? shift : 'Unknown Error';
    confess "Pipe is in an invalid state '$self->{+INVALID_STATE}'";
}

sub read_size {
    my $self = shift;
    ($self->{+READ_SIZE}) = @_ if @_;
    return $self->{+READ_SIZE} ||= DEFAULT_READ_SIZE();
}

sub use_io_select {
    my $self = shift;
    if (@_) {
        croak "IO::Select is not installed, cannot enable use_io_select" if $_[0] && !HAVE_IO_SELECT;
        croak "Cannot turn off use_io_select while partial_timeout is set"
            if !$_[0] && $self->{+PARTIAL_TIMEOUT} && $self->{+RH};
        $self->{+USE_IO_SELECT} = $_[0] ? 1 : 0;
        delete $self->{_select} unless $_[0];
    }
    return 0 unless HAVE_IO_SELECT;
    my $val = $self->{+USE_IO_SELECT};
    return defined($val) ? ($val ? 1 : 0) : IS_WIN32 ? 0 : 1;
}

sub partial_timeout {
    my $self = shift;

    croak "Not a reader" unless $self->{+RH};

    if (@_) {
        my ($seconds) = @_;
        if (defined $seconds) {
            croak "partial_timeout must be a positive number of seconds"
                unless Scalar::Util::looks_like_number($seconds) && $seconds > 0;
            croak "partial_timeout is not supported on Windows" if IS_WIN32;
            croak "partial_timeout requires use_io_select" unless $self->use_io_select;
        }
        $self->{+PARTIAL_TIMEOUT} = $seconds;
        delete $self->{+STATE}->{watch} if $self->{+STATE};    # clocks restart
    }

    return $self->{+PARTIAL_TIMEOUT};
}

# Seconds for partial_timeout, from the monotonic clock where the system has
# one. The first call loads Time::HiRes, picks the clock and replaces _now()
# with it, so later calls skip the choice and a sub call.
sub _now {
    require Time::HiRes;
    my $mono = eval { Time::HiRes::CLOCK_MONOTONIC() };
    my $clock = (defined($mono) && eval { Time::HiRes::clock_gettime($mono); 1 })
        ? sub { Time::HiRes::clock_gettime($mono) }
        : \&Time::HiRes::time;

    no warnings 'redefine';
    *_now = $clock;
    return $clock->();
}

# With partial_timeout, give up on messages whose writer had room to send the
# rest and did not within the timeout. The clock for a message starts once
# its writer had room: the reader found the pipe empty ($drained), or read a
# pipe's worth since the message's last part. Returns how many messages were
# given up on, and the seconds until the next deadline (undef with none
# pending).
sub _check_partials {
    my ($self, $drained) = @_;

    my $state   = $self->{+STATE};
    my $buffers = $state && $state->{buffers};
    unless ($buffers && %$buffers) {
        delete $state->{watch} if $state;
        return (0, undef);
    }

    my $timeout = $self->{+PARTIAL_TIMEOUT};
    my $read    = $self->{_bytes_read} // 0;
    my $cycle   = $self->size || DEFAULT_READ_SIZE();
    my $now     = _now();
    my $watch   = $state->{watch} //= {};

    delete $watch->{$_} for grep { !exists $buffers->{$_} } keys %$watch;

    my ($expired, $wait) = (0, undef);
    for my $tag (sort keys %$buffers) {
        my $parts = @{$state->{parts}->{$tag}};
        my $rec   = $watch->{$tag};
        $rec = $watch->{$tag} = {parts => $parts, read => $read} unless $rec && $rec->{parts} == $parts;
        $rec->{start} //= $now if $drained || $read - $rec->{read} >= $cycle;

        my $left = defined($rec->{start}) ? $rec->{start} + $timeout - $now : $timeout;
        if ($left <= 0) {
            # The deadline passed, but the rest of the message may already be
            # in the pipe. Give up only once the pipe is empty, or after
            # another pipe's worth has been read.
            $rec->{due} //= $read;
            if ($drained || $read - $rec->{due} >= $cycle) {
                delete $watch->{$tag};
                $self->_lose_partial($tag, 'timed out waiting for the rest of the message');
                $expired++;
                next;
            }
            $left = 0;
        }

        $wait = $left if !defined($wait) || $left < $wait;
    }

    return ($expired, $wait);
}

sub fill_buffer {
    my $self = shift;

    $self->throw_invalid() if $self->{+INVALID_STATE};

    my $rh = $self->{+RH} or die "Not a read handle";

    return 0 if $self->{+EOF};

    $self->{+IN_BUFFER_SIZE} //= 0;

    my $to_read = $self->{+READ_SIZE} || DEFAULT_READ_SIZE();

    my $use_select = $self->use_io_select;

    if ($use_select) {
        my $sel      = $self->{_select} //= IO::Select->new($rh);
        my $blocking = $self->{+READ_BLOCKING} // 1;
        my $timeout  = $self->{+PARTIAL_TIMEOUT};

        while (1) {
            my ($expired, $wait) = $timeout ? $self->_check_partials(0) : (0, undef);
            return 0 if $expired;

            # Look without waiting first, so an empty pipe is seen as empty
            # even when other writers keep a blocking wait short.
            if ($timeout || !$blocking) {
                local $! = 0;
                last if $sel->can_read(0);

                # Nothing to read: the pipe is empty, so every writer had room.
                if ($timeout && !$RETRY_ERRNO{0 + $!}) {
                    ($expired, $wait) = $self->_check_partials(1);
                    return 0 if $expired;
                }
                return 0 unless $blocking;
            }

            # A blocking reader waits no longer than the next deadline.
            local $! = 0;
            last if $sel->can_read($wait);

            # A signal or the deadline ended the wait, so wait again. A
            # select error is left for the sysread below to report.
            next if !$! || $RETRY_ERRNO{0 + $!};
            last;
        }
    }
    elsif (IS_WIN32 && defined($self->{+READ_BLOCKING}) && !$self->{+READ_BLOCKING}) {
        $to_read = min($self->_win32_pipe_ready(), $to_read);
    }

    return 0 unless $to_read;

    while (1) {
        my $rbuff = '';
        my $got = sysread($rh, $rbuff, $to_read);
        unless(defined $got) {
            return 0 if $NONBLOCK_ERRNO{0 + $!};    # Non-blocking, nothing to read
            if ($RETRY_ERRNO{0 + $!}) {
                next unless $use_select; # retry on EINTR in fallback mode
                return 0;               # IO::Select handles EINTR
            }
            croak "Could not read from the pipe: $!";
        }

        if ($got) {
            $self->{+IN_BUFFER} .= $rbuff;
            $self->{+IN_BUFFER_SIZE} += $got;
            $self->{_bytes_read} += $got if $self->{+PARTIAL_TIMEOUT};
            return $got;
        }
        else {
            $self->{+EOF} = 1;
            return 0;
        }
    }
}

sub eof {
    my $self = shift;

    $self->throw_invalid() if $self->{+INVALID_STATE};

    # Anything buffered means not EOF, and reading first would make a blocking
    # reader wait for more data while it already has some.
    return 0 if $self->_buffered;
    return 0 if $self->fill_buffer;
    return $self->{+EOF} ? 1 : 0;
}

# True when data, a message being assembled, or an unreported error is
# waiting in the buffers.
sub _buffered {
    my $self = shift;

    return 1 if $self->{+IN_BUFFER_SIZE};

    if (my $state = $self->{+STATE}) {
        return 1 if $state->{errors};
        return 1 if $state->{buffers} && %{$state->{buffers}};
    }

    my $buffer = $self->{+MIXED_BUFFER};
    return 1 if $buffer && length($buffer->{lines});

    return 0;
}

sub _fh_mode {
    my $self = shift;
    my ($fh) = @_;

    my $mode = fcntl($fh, Fcntl::F_GETFL(), 0) // return undef;
    return '<&' if $mode == Fcntl::O_RDONLY();
    return '>&' if $mode == Fcntl::O_WRONLY();
    return undef;
}

my %MODE_TO_DIR = (
    '<&'  => RH(),
    '<&=' => RH(),
    '>&'  => WH(),
    '>&=' => WH(),
);

# Options the constructors accept.
my %PARAMS = map { $_ => 1 } qw/mixed_data_mode partial_timeout read_blocking read_size use_io_select write_blocking/;

sub _check_params {
    my ($class, $params) = @_;

    for my $key (sort keys %$params) {
        croak "Unknown option '$key'. Valid options: " . join(', ', sort keys %PARAMS) unless $PARAMS{$key};
    }

    croak "IO::Select is not installed, cannot enable use_io_select"
        if $params->{+USE_IO_SELECT} && !HAVE_IO_SELECT;
}

sub read_fifo {
    my $class = shift;
    my ($fifo, %params) = @_;

    $class->_check_params(\%params);
    croak "File '$fifo' is not a pipe (-p check)" unless -p $fifo;

    open(my $fh, '+<', $fifo) or die "Could not open fifo ($fifo) for reading: $!";
    binmode($fh);

    return $class->_new_from_params(\%params, RH() => $fh);
}

sub write_fifo {
    my $class = shift;
    my ($fifo, %params) = @_;

    $class->_check_params(\%params);
    croak "File '$fifo' is not a pipe (-p check)" unless -p $fifo;

    open(my $fh, '>', $fifo) or die "Could not open fifo ($fifo) for writing: $!";
    binmode($fh);

    return $class->_new_from_params(\%params, WH() => $fh);
}

sub from_fh {
    my $class = shift;

    # Mode is optional: from_fh($fh, %params) or from_fh($mode, $fh, %params).
    my $mode;
    $mode = shift if @_ && !ref($_[0]) && $MODE_TO_DIR{$_[0]};
    my $ifh = shift;
    my %params = @_;

    $class->_check_params(\%params);

    croak "Filehandle is not a pipe (-p check)" unless -p $ifh;

    $mode //= $class->_fh_mode($ifh) // croak "Could not determine filehandle mode, please specify '>&' or '<&'";
    my $dir = $MODE_TO_DIR{$mode} // croak "Invalid mode: $mode";

    open(my $fh, $mode, $ifh) or croak "Could not clone ($mode) filehandle: $!";
    binmode($fh);

    return $class->_new_from_params(\%params, $dir => $fh);
}

sub from_fd {
    my $class = shift;
    my ($mode, $fd, %params) = @_;

    $class->_check_params(\%params);

    my $dir = $MODE_TO_DIR{$mode} // croak "Invalid mode: $mode";
    open(my $fh, $mode, $fd) or croak "Could not open ($mode) fd$fd: $!";

    croak "Filehandle is not a pipe (-p check)" unless -p $fh;

    binmode($fh);
    return $class->_new_from_params(\%params, $dir => $fh);
}

sub _new_from_params {
    my ($class, $params, @handles) = @_;

    my $mixed = delete $params->{mixed_data_mode};
    my $rb    = delete $params->{+READ_BLOCKING};
    my $wb    = delete $params->{+WRITE_BLOCKING};
    my $pt    = delete $params->{+PARTIAL_TIMEOUT};

    my $self = bless({%$params, @handles}, $class);
    $self->set_mixed_data_mode() if $mixed;

    # Each end takes its own option and ignores the other, so pair() can pass
    # both to both. After mixed mode, which makes a reader non-blocking.
    $self->read_blocking($rb)  if defined($rb) && $self->{+RH};
    $self->write_blocking($wb) if defined($wb) && $self->{+WH};
    $self->partial_timeout($pt) if defined($pt) && $self->{+RH};

    return $self;
}

sub new {
    my $class = shift;
    my (%params) = @_;

    $class->_check_params(\%params);

    my ($rh, $wh);
    pipe($rh, $wh) or die "Could not create pipe: $!";

    binmode($wh);
    binmode($rh);

    return $class->_new_from_params(\%params, RH() => $rh, WH() => $wh);
}

sub pair {
    my $class = shift;
    my (%params) = @_;

    $class->_check_params(\%params);

    my ($rh, $wh);
    pipe($rh, $wh) or die "Could not create pipe: $!";

    binmode($wh);
    binmode($rh);

    my $r = $class->_new_from_params({%params}, RH() => $rh);
    my $w = $class->_new_from_params({%params}, WH() => $wh);

    return ($r, $w);
}

sub set_mixed_data_mode {
    my $self = shift;

    $self->throw_invalid() if $self->{+INVALID_STATE};

    $self->read_blocking(0) if $self->{+RH};

    $self->{+MIXED_DATA_MODE} = 1;
}

# Turn the bytes of a message sent with SIZE_UTF8_FLAG back into the string the
# writer had, stored as UTF-8 just as it was sent. Modifies the argument.
sub _mark_utf8 {
    utf8::decode($_[1]);
    utf8::upgrade($_[1]);
    return;
}

sub get_line_burst_or_data {
    my $self = shift;
    my %params = @_;

    $self->{+RH} // croak "Not a read handle";
    croak "Not in mixed_data_mode" unless $self->{+MIXED_DATA_MODE};

    my $buffer = $self->{+MIXED_BUFFER} //= {lines => ''};

    while (1) {
        # An error is queued as soon as its frame is taken, so it is next in
        # the stream. The one exception is unfinished line text before a
        # frame cut off at EOF, which came first.
        if ($self->{+STATE} && $self->{+STATE}->{errors}) {
            return (line => substr($buffer->{lines}, 0, length($buffer->{lines}), ''))
                if $self->{+EOF} && !$self->{+IN_BUFFER_SIZE} && length($buffer->{lines});
            return (error => $self->_next_error);
        }

        # Everything before the next frame is line data.
        if ($self->{+IN_BUFFER_SIZE}) {
            my $at = index($self->{+IN_BUFFER}, FRAME_START);
            $at = $self->{+IN_BUFFER_SIZE} if $at < 0;
            if ($at) {
                $buffer->{lines} .= substr($self->{+IN_BUFFER}, 0, $at, '');
                $self->{+IN_BUFFER_SIZE} -= $at;
            }
        }

        if (length($buffer->{lines})) {
            # A line ends at \n, \r\n, or a lone \r. index and 4-arg substr
            # keep this linear: split or a regex match would copy the rest of
            # the buffer for every line.
            my $nl  = index($buffer->{lines}, "\n");
            my $cr  = index($nl < 0 ? $buffer->{lines} : substr($buffer->{lines}, 0, $nl), "\r");
            my $end = ($cr >= 0 && $cr != $nl - 1) ? $cr + 1 : $nl + 1;

            # A lone \r at the very end may be the first half of a \r\n split
            # across reads, so wait for the next byte. Do not wait when a frame
            # already follows it or no more data is coming.
            $end = 0
                if $cr + 1 == $end && $end == length($buffer->{lines})
                && !$self->{+IN_BUFFER_SIZE} && !$self->{+EOF};

            return (line => substr($buffer->{lines}, 0, $end, '')) if $end;

            return (line => substr($buffer->{lines}, 0, length($buffer->{lines}), ''))
                if $self->{+EOF} && !$self->{+IN_BUFFER_SIZE};
        }

        if ($self->{+IN_BUFFER_SIZE}) {
            my $got = $self->_take_frame($buffer);
            return @$got if ref $got;
            next if $got;
        }

        next if $self->fill_buffer;
        next if $self->{+STATE} && $self->{+STATE}->{errors};    # a timeout

        # At EOF, _take_frame and the line code above always make progress.
        next if $self->{+EOF} && ($self->{+IN_BUFFER_SIZE} || length($buffer->{lines}));
        next if $self->{+EOF} && $self->_report_eof;

        return (peek => $buffer->{lines}) if $params{peek_line} && length($buffer->{lines});
        return;
    }
}

# Take the frame at the front of the input buffer, which starts with
# FRAME_START. Returns [burst => $data] or [message => $data] for a burst or
# a finished message, 1 for other progress, and 0 when the rest of the frame
# has not arrived. At EOF it never returns 0: a frame cut short is reported
# as an error. A FRAME_START that starts no frame, or whose header fails
# _frame_ok(), is line data.
sub _take_frame {
    my ($self, $buffer) = @_;

    my $have = $self->{+IN_BUFFER_SIZE};
    my $type = $have > 1 ? substr($self->{+IN_BUFFER}, 1, 1) : '';
    my $head = $type eq FRAME_BURST ? BURST_HEAD : $type eq FRAME_MESSAGE ? MESSAGE_HEAD : 0;

    if ($head) {
        # A real frame is one atomic write, so a header cut short at EOF was
        # printed text.
        return 0 if $have < $head && !$self->{+EOF};
        $type = 'not a frame' unless $have >= $head && _frame_ok($self->{+IN_BUFFER}, $type);
    }

    if ($type eq FRAME_BURST) {
        my $size = unpack('x2 n', $self->{+IN_BUFFER});
        if ($have >= BURST_HEAD + $size) {
            substr($self->{+IN_BUFFER}, 0, BURST_HEAD, '');
            $self->{+IN_BUFFER_SIZE} -= BURST_HEAD + $size;
            return [burst => substr($self->{+IN_BUFFER}, 0, $size, '')];
        }
        return 0 unless $self->{+EOF};
        my $bytes = $self->_take_rest;
        $self->_queue_error(reason => 'the pipe closed partway through a burst', partial => substr($bytes, BURST_HEAD));
        return 1;
    }

    if ($type eq FRAME_MESSAGE) {
        my @part = $self->_take_part(2, MESSAGE_HEAD);
        unless (@part) {
            return 0 unless $self->{+EOF};
            $self->_truncated(2, MESSAGE_HEAD);
            return 1;
        }
        my ($message, $flags) = $self->_assemble(@part);
        return 1 unless defined $message;
        $self->_mark_utf8($message) if $flags & SIZE_UTF8_FLAG;
        return [message => $message];
    }

    # Not a frame, or the type byte has not arrived yet.
    return 0 unless length($type) || $self->{+EOF};
    $buffer->{lines} .= substr($self->{+IN_BUFFER}, 0, 1, '');
    $self->{+IN_BUFFER_SIZE}--;
    return 1;
}

# True when the $type frame header at the start of the buffer could have come
# from a writer: its length fits in one atomic write, and its check matches.
sub _frame_ok {
    my $type = $_[1];

    if ($type eq FRAME_BURST) {
        my ($size, $check) = unpack('x2 n N', $_[0]);
        return $size + BURST_HEAD <= PIPE_BUF && $check == ($size ^ FRAME_CHECK);
    }

    my ($sum, $size, $check) = unpack('x2 %32N4 X4 L N', $_[0]);
    return ($size & SIZE_MASK) <= PIPE_BUF - MESSAGE_HEAD && $check == ($sum ^ FRAME_CHECK);
}

# The start of a mixed data mode message part: FRAME_START, the type, the
# 16-byte $header, and the check of that header.
sub _message_head {
    my ($header) = @_;
    return FRAME_START . FRAME_MESSAGE . $header . pack('N', unpack('%32N4', $header) ^ FRAME_CHECK);
}

# This is a heavily modified version of a pattern suggested on Stack Overflow
# and also used in Win32::PowerShell::IPC.
my $peek_named_pipe;
sub _win32_pipe_ready {
    my $self = shift;
    my $wh = Win32API::File::FdGetOsFHandle(fileno($self->{+RH}));

    my $buf = "";
    my $buflen = 0;

    $peek_named_pipe //= Win32::API->new("kernel32", 'PeekNamedPipe', 'NPIPPP', 'N')
        || die "Can't load PeekNamedPipe from kernel32.dll";

    my $got    = pack('L', 0);
    my $avail  = pack('L', 0);
    my $remain = pack('L', 0);

    my $ret = $peek_named_pipe->Call($wh, $buf, $buflen, $got, $avail, $remain);

    $self->{+EOF} = 1 if $ret == 0;

    return unpack('L', $avail);
}

my $set_named_pipe_handle_state;
sub _win32_set_pipe_state {
    my $self = shift;
    my ($state) = @_;
    my $wh = Win32API::File::FdGetOsFHandle(fileno($self->{+WH}));

    $set_named_pipe_handle_state //= Win32::API->new("kernel32", 'SetNamedPipeHandleState', 'NPPP', 'N')
        || die "Can't load SetNamedPipeHandleState from kernel32.dll";

    # PIPE_WAIT is 0, PIPE_NOWAIT is 1.
    my $lpmode = $state ? pack('L', 0x00000000) : pack('L', 0x00000001);

    my $ret = $set_named_pipe_handle_state->Call($wh, $lpmode, +0, +0);

    return $ret;
}

sub read_blocking {
    my $self = shift;
    my $rh   = $self->{+RH} or croak "Not a reader";

    ($self->{+READ_BLOCKING}) = @_ if @_;

    unless (IS_WIN32) {
        $rh->blocking(@_);
    }

    return $self->{+READ_BLOCKING} // 1;
}

sub write_blocking {
    my $self = shift;
    my $wh   = $self->{+WH} or croak "Not a writer";

    return $self->{+WRITE_BLOCKING} // 1 unless @_;

    my ($val) = @_;
    $self->{+WRITE_BLOCKING} = $val;

    if (IS_WIN32) {
        $self->_win32_set_pipe_state($val);
    }
    else {
        my $flags = fcntl($wh, &Fcntl::F_GETFL, 0);
        die $! unless defined $flags;
        if   ($val) { $flags &= ~&Fcntl::O_NONBLOCK }
        else        { $flags |= &Fcntl::O_NONBLOCK }
        fcntl($wh, &Fcntl::F_SETFL, $flags) || die $!;
    }

    return $self->{+WRITE_BLOCKING};
}

sub blocking {
    my $self = shift;

    if ($self->{+RH} && !$self->{+WH}) {
        return $self->read_blocking(@_);
    }
    elsif ($self->{+WH} && !$self->{+RH}) {
        return $self->write_blocking(@_);
    }

    my $r = $self->read_blocking(@_);
    my $w = $self->write_blocking(@_);

    return 1 if $r && $w;
    return 0 if !$r && !$w;
    return undef;
}

sub size {
    my $self = shift;
    return unless defined &Fcntl::F_GETPIPE_SZ;
    my $fh = $self->{+WH} // $self->{+RH};
    fcntl($fh, Fcntl::F_GETPIPE_SZ(), 0);
}

sub resize {
    my $self = shift;
    my ($size) = @_;

    # The kernel takes an int, so a larger value would wrap and shrink the
    # pipe while reporting success.
    croak "Invalid pipe size: " . ($size // 'undef')
        unless defined($size) && $size =~ m/\A[0-9]+\z/ && $size > 0 && $size <= 2**31 - 1;

    return unless defined &Fcntl::F_SETPIPE_SZ;
    my $fh = $self->{+WH} // $self->{+RH};

    # Force numeric. fcntl(F_SETPIPE_SZ) takes a string as a buffer and fails
    # with EINVAL.
    fcntl($fh, Fcntl::F_SETPIPE_SZ(), $size + 0);
}

my $ONE_MB = 1 * 1024 * 1024;

sub max_size {
    return $ONE_MB unless -e '/proc/sys/fs/pipe-max-size';

    open(my $max, '<', '/proc/sys/fs/pipe-max-size') or return $ONE_MB;
    chomp(my $val = <$max>);
    close($max);
    # Force numeric. Callers may pass this to fcntl(F_SETPIPE_SZ), which takes
    # a string as a buffer and fails with EINVAL.
    return ($val + 0) || $ONE_MB;
}

sub resize_or_max {
    my $self = shift;
    my ($size) = @_;
    $size = min($size, $self->max_size);
    $self->resize($size);
}

sub is_reader {
    my $self = shift;
    return 1 if $self->{+RH} && !$self->{+WH};
    return undef;
}

sub is_writer {
    my $self = shift;
    return 1 if $self->{+WH} && !$self->{+RH};
    return undef;
}

sub clone_writer {
    my $self = shift;
    open(my $fh, '>&:raw', $self->{+WH}) or die "Could not clone filehandle: $!";
    return $self->_clone(WH() => $fh);
}

sub clone_reader {
    my $self = shift;
    open(my $fh, '<&:raw', $self->{+RH}) or die "Could not clone filehandle: $!";
    return $self->_clone(RH() => $fh);
}

# A new object on the cloned handle, with this object's settings. The handles
# share their blocking flag, so the clone copies the blocking setting rather
# than changing it.
sub _clone {
    my $self = shift;
    my @keys = (READ_SIZE(), USE_IO_SELECT(), MIXED_DATA_MODE(), READ_BLOCKING(), WRITE_BLOCKING(), PARTIAL_TIMEOUT());
    return bless({@_, map { exists($self->{$_}) ? ($_ => $self->{$_}) : () } @keys}, ref($self));
}

sub writer {
    my $self = shift;

    croak "pipe was set to reader, cannot set to writer" unless $self->{+WH};

    return 1 unless $self->{+RH};

    close(delete $self->{+RH});
    return 1;
}

sub reader {
    my $self = shift;

    croak "pipe was set to writer, cannot set to reader" unless $self->{+RH};

    return 1 unless $self->{+WH};

    $self->_flush_before_close;
    close(delete $self->{+WH});
    return 1;
}

# Buffered bursts from non-blocking writes must not be silently dropped when
# the write handle goes away (DESTROY would also croak trying to flush them
# without a handle).
sub _flush_before_close {
    my $self = shift;
    return if $self->{+HIT_EPIPE} || $self->{+INVALID_STATE};
    $self->flush(blocking => 1) if $self->pending_output;
}

sub close {
    my $self = shift;
    if ($self->{+WH}) {
        $self->_flush_before_close;
        close(delete $self->{+WH});
    }
    close(delete $self->{+RH}) if $self->{+RH};
    return;
}

# The bytes write_burst() sends for $data, or undef when they do not fit in
# one atomic write.
sub _burst_frame {
    my ($self, $data) = @_;

    # Send the bytes the string is stored as. There is no header to mark a
    # UTF-8 string, so the reader gets the bytes.
    $data = "$data" if ref $data;
    utf8::encode($data) if utf8::is_utf8($data);

    my $size = length($data);
    return $size <= PIPE_BUF ? $data : undef unless $self->{+MIXED_DATA_MODE};

    return undef if $size > MAX_BURST || $size + BURST_HEAD > PIPE_BUF;
    return FRAME_START . FRAME_BURST . pack('nN', $size, $size ^ FRAME_CHECK) . $data;
}

sub fits_in_burst {
    my $self = shift;
    my $frame = $self->_burst_frame(@_) // return undef;
    return length($frame);
}

sub write_burst {
    my $self = shift;
    croak "write_burst requires defined data" unless defined $_[0];
    my $frame = $self->_burst_frame(@_) // return undef;

    $self->_check_writable;
    return 1 unless length($frame);    # an empty plain burst sends nothing

    push @{$self->_out_queue(_get_tid())} => $frame;
    $self->flush();

    return 1;
}

sub DESTROY {
    my $self = shift;
    local ($., $@, $!, $^E, $?);
    return if $self->{+HIT_EPIPE} || $self->{+INVALID_STATE};
    $self->flush(blocking => 1) if $self->{+WH} && $self->pending_output;
}

sub pending_output {
    my $self = shift;
    my $buffer = $self->{+OUT_BUFFER} or return 0;
    return @$buffer ? 1 : 0;
}

sub flush {
    my $self = shift;
    my %params = @_;
    my $blocking = $params{blocking} // $self->{+WRITE_BLOCKING} // 1;

    my $buffer = $self->{+OUT_BUFFER} // return;
    $buffer = $self->_out_queue(_get_tid()) if @$buffer;

    # A signal handler that writes to this pipe while a flush is blocked would
    # otherwise send the head entry a second time and drop the next one. Its
    # parts stay queued, and this loop sends them in order.
    return if $self->{_flushing};
    local $self->{_flushing} = 1;

    while (@$buffer) {
        my $got = $self->_write_burst($buffer->[0]);

        return unless $blocking || defined $got;

        unless (defined $got) {
            # On Hurd every part goes out with a non-blocking send(), so wait
            # for the reader to make room instead of spinning.
            if (IS_HURD) {
                require Time::HiRes;
                Time::HiRes::sleep(0.001);
            }
            next;
        }

        shift @$buffer;
    }

    return;
}

sub _write_burst {
    my $self = shift;
    my ($data) = @_;
    my $size = length($data);

    my $wh = $self->{+WH} or croak "Cannot call write on a pipe reader";

    croak "Disconnected pipe" if $self->{+HIT_EPIPE};

    my $wrote;
    SWRITE: {
        if (IS_HURD) {
            # A named FIFO is not a socket, so it gets a plain write.
            $wrote = send($wh, $data, MSG_DONTWAIT);
            $wrote = syswrite($wh, $data, $size) if !defined($wrote) && $! == ENOTSOCK;
        }
        else {
            $wrote = syswrite($wh, $data, $size);
        }

        # $! is only meaningful when syswrite fails.
        unless (defined $wrote) {
            if ($! == EPIPE || (IS_WIN32 && $! == 22)) {
                $self->{+HIT_EPIPE} = 1;
                delete $self->{+OUT_BUFFER};
                croak "Disconnected pipe";
            }
            return undef if $NONBLOCK_ERRNO{0 + $!} || (IS_WIN32 && $! == 28);    # Non-blocking, pipe full
            redo SWRITE if $RETRY_ERRNO{0 + $!};
            $self->throw_invalid("syswrite failed: $!");
        }

        redo SWRITE unless $wrote;
        last SWRITE if $wrote == $size;
        die "partial write: $wrote vs $size: $!";
    }

    return $wrote;
}

# Croak before anything is queued, so a write that cannot happen leaves no
# output behind.
sub _check_writable {
    my $self = shift;
    my $wh = $self->{+WH} or croak "Cannot call write on a pipe reader";
    croak "Cannot call write on a closed pipe" unless defined fileno($wh);
    croak "Disconnected pipe" if $self->{+HIT_EPIPE};
}

# The output queue, for the caller to add to. Queued output belongs to the
# process and thread that queued it: a forked child or a cloned thread drops
# what it inherited, because the original still holds those frames and sends
# them itself.
sub _out_queue {
    my ($self, $tid) = @_;
    my $owner = "$$:$tid";
    my $queue = $self->{+OUT_BUFFER} //= [];

    @$queue = () if @$queue && ($self->{+OUT_OWNER} // $owner) ne $owner;
    $self->{+OUT_OWNER} = $owner unless @$queue;

    return $queue;
}

sub write_message {
    my $self = shift;
    my ($data) = @_;

    croak "write_message requires a defined message" unless defined $data;
    $self->_check_writable;

    # Stringify an object first, because the UTF-8 check must look at its
    # string, not the reference.
    $data = "$data" if ref $data;

    # Send the bytes the string is stored as, and flag a UTF-8 string so the
    # reader can hand back the same string.
    my $flag = 0;
    if (utf8::is_utf8($data)) {
        utf8::encode($data);
        $flag = SIZE_UTF8_FLAG;
    }

    # $data is a byte string from here on (encoded above if it was UTF-8), so
    # core length and substr count bytes.
    my $tid    = _get_tid();
    my $mixed  = $self->{+MIXED_DATA_MODE};
    my $chunk  = $mixed ? PIPE_BUF - MESSAGE_HEAD : $dsize;
    my $queue  = $self->_out_queue($tid);
    my $dtotal = length($data);

    # An empty message still needs one part, or it would never be sent.
    my $parts = int($dtotal / $chunk);
    $parts++ if $dtotal % $chunk || !$parts;

    # Most messages are one part, so skip the loop for them. The frame head is
    # written out here, not built by _message_head(), to save a sub call.
    if ($parts == 1) {
        my $header = pack("l2L2", $$, $tid, 0, $dtotal | $flag);
        push @$queue => $mixed
            ? FRAME_START . FRAME_MESSAGE . $header . pack('N', unpack('%32N4', $header) ^ FRAME_CHECK) . $data
            : $header . $data;
    }
    else {
        my $id = $parts - 1;
        for (my $part = 0; $part < $parts; $part++) {
            my $bytes = substr($data, $part * $chunk, $chunk);
            my $cont  = $part ? SIZE_CONT_FLAG : 0;
            my $header = pack("l2L2", $$, $tid, $id--, length($bytes) | $flag | $cont);
            push @$queue => ($mixed ? _message_head($header) : $header) . $bytes;
        }
    }

    $self->flush();
    return $parts;
}

# Take one whole message part off the front of the buffer, but only if all of
# it is already there: $lead bytes (the frame start and type in mixed mode),
# the 16 byte header, the check in mixed mode, then the payload. $skip is the
# number of bytes before the payload. Returns ($pid, $tid, $id, $flags,
# $data), or nothing (buffer untouched) when the part is incomplete.
sub _take_part {
    my ($self, $lead, $skip) = @_;

    my $have = $self->{+IN_BUFFER_SIZE} or return;
    return if $have < $skip;

    my ($pid, $tid, $id, $size) = $lead
        ? unpack("x$lead l2L2", $self->{+IN_BUFFER})
        : unpack('l2L2', $self->{+IN_BUFFER});
    my $flags = $size & (SIZE_UTF8_FLAG | SIZE_CONT_FLAG);
    $size &= SIZE_MASK;

    # Plain mode has no frame marker to find the next part by, so a size no
    # writer could have sent means the stream is misaligned for good.
    $self->throw_invalid("Impossible message part size $size, the stream is misaligned")
        if $size > PIPE_BUF - $skip;

    my $total = $skip + $size;
    return if $have < $total;

    substr($self->{+IN_BUFFER}, 0, $skip, '');
    my $data = substr($self->{+IN_BUFFER}, 0, $size, '');
    $self->{+IN_BUFFER_SIZE} = $have - $total;

    return ($pid, $tid, $id, $flags, $data);
}

# Add one part to the reassembly state. Returns ($message, $flags, $parts)
# once the final part (id 0) arrives, nothing before that. $parts lists the
# part ids received, and is undef for a single-part message with no earlier
# parts pending, which skips the bookkeeping entirely. A message that cannot
# be completed is queued as an error instead.
sub _assemble {
    my ($self, $pid, $tid, $id, $flags, $data) = @_;

    my $state   = $self->{+STATE} //= {};
    my $buffers = $state->{buffers};
    return ($data, $flags) if $id == 0 && !($flags & SIZE_CONT_FLAG) && !($buffers && %$buffers);

    my $tag     = "$pid:$tid";
    my $pending = $buffers && exists $buffers->{$tag};

    if ($flags & SIZE_CONT_FLAG) {
        $state->{orphans}->{$tag} = 1 unless $pending;
    }
    elsif ($pending) {
        $self->_lose_partial($tag, 'the writer started another message before finishing this one');
    }

    push @{$state->{parts}->{$tag} //= []} => $id;
    # Append in place. Rebuilding the string per part is quadratic in message
    # size.
    $state->{buffers}->{$tag} .= $data;
    return unless $id == 0;

    if ($state->{orphans} && $state->{orphans}->{$tag}) {
        $self->_lose_partial($tag, 'the first part never arrived');
        return;
    }

    my $parts = delete $state->{parts}->{$tag};
    return (delete($state->{buffers}->{$tag}), $flags, $parts);
}

# Queue an error for get_line_burst_or_data() to return or read_message() to
# throw. Fields not given are unknown.
sub _queue_error {
    my ($self, %info) = @_;
    push @{($self->{+STATE} //= {})->{errors}} => {
        pid            => undef,
        tid            => undef,
        parts_expected => undef,
        parts_received => 0,
        bytes_received => length($info{partial}),
        %info,
    };
    return;
}

# Give up on the message being assembled for $tag and queue it as an error.
sub _lose_partial {
    my ($self, $tag, $reason) = @_;

    my $state  = $self->{+STATE};
    my $parts  = delete $state->{parts}->{$tag};
    my $data   = delete $state->{buffers}->{$tag};
    my $orphan = $state->{orphans} && delete $state->{orphans}->{$tag};
    my ($pid, $tid) = split /:/, $tag;

    $self->_queue_error(
        pid            => $pid,
        tid            => $tid,
        reason         => $reason,
        parts_expected => $orphan ? undef : $parts->[0] + 1,
        parts_received => scalar(@$parts),
        partial        => $data,
    );
}

# Remove and return everything in the input buffer.
sub _take_rest {
    my $self  = shift;
    my $bytes = substr($self->{+IN_BUFFER}, 0, $self->{+IN_BUFFER_SIZE}, '');
    $self->{+IN_BUFFER_SIZE} = 0;
    return $bytes;
}

# At EOF the rest of the buffer is a message part that was cut short. $lead
# is the number of frame bytes before its header, and $skip the number before
# its payload.
sub _truncated {
    my ($self, $lead, $skip) = @_;

    my $bytes  = $self->_take_rest;
    my $reason = 'the pipe closed partway through a message part';

    return $self->_queue_error(reason => $reason, partial => substr($bytes, $lead))
        if length($bytes) < $lead + $psize;

    my ($pid, $tid, undef, $size) = unpack("x$lead l2L2", $bytes);

    # If the cut-off part continues a message already being assembled, report
    # that message once, with this part's bytes added.
    my $state = $self->{+STATE};
    my $tag   = "$pid:$tid";
    if (($size & SIZE_CONT_FLAG) && $state && $state->{buffers} && exists $state->{buffers}->{$tag}) {
        $state->{buffers}->{$tag} .= substr($bytes, $skip);
        return $self->_lose_partial($tag, $reason);
    }

    $self->_queue_error(pid => $pid, tid => $tid, reason => $reason, partial => substr($bytes, $skip));
}

# At EOF, every message still being assembled will never finish. Queues an
# error for each and returns how many errors are waiting.
sub _report_eof {
    my $self  = shift;
    my $state = $self->{+STATE} or return 0;

    $self->_lose_partial($_, 'the pipe closed before the message finished') for sort keys %{$state->{buffers} // {}};

    return $state->{errors} ? scalar(@{$state->{errors}}) : 0;
}

# Remove and return the oldest queued error.
sub _next_error {
    my $self   = shift;
    my $state  = $self->{+STATE} or return;
    my $errors = $state->{errors} or return;

    my $info = shift @$errors;
    delete $state->{errors} unless @$errors;
    return $info;
}

sub _error_string {
    my ($self, $info) = @_;

    my $from = defined($info->{pid}) ? "pid $info->{pid} tid $info->{tid}" : "an unknown writer";
    my $got  = defined($info->{parts_expected})
        ? "got $info->{parts_received} of $info->{parts_expected} parts"
        : "got $info->{bytes_received} bytes";

    return "Lost a message from $from: $info->{reason} ($got)";
}

sub read_message {
    my $self = shift;
    my %params = @_;

    my ($id, $out, $flags) = $self->_extract_message(%params);

    return unless defined $id;

    if ($flags && $flags & SIZE_UTF8_FLAG) {
        if ($params{debug}) { $self->_mark_utf8($out->{message}) }
        else                 { $self->_mark_utf8($out) }
    }

    return $out;
}

sub _extract_message {
    my $self   = shift;
    my %params = @_;

    while (1) {
        croak $self->_error_string($self->_next_error) if $self->{+STATE} && $self->{+STATE}->{errors};

        # Take a part only once all of it is buffered. Until then its header
        # stays in the buffer, so nothing is held in state between calls.
        # When the part is incomplete, one read usually brings the rest.
        my @part = $self->_take_part(0, $psize);
        unless (@part) {
            next if $self->fill_buffer;
            next if $self->{+STATE} && $self->{+STATE}->{errors};    # a timeout

            # Nothing more came: EOF, or a non-blocking read found nothing. At
            # EOF, leftover bytes are a part that was cut short, and messages
            # still being assembled will never finish. Report them rather than
            # look like a clean EOF.
            return unless $self->{+EOF};
            $self->_truncated(0, $psize) if $self->{+IN_BUFFER_SIZE};
            next if $self->_report_eof;
            return;
        }

        my ($pid, $tid, $id) = @part;
        my ($message, $flags, $parts) = $self->_assemble(@part);

        next unless defined $message;

        return ($id, $message, $flags) unless $params{debug};
        return ($id, {message => $message, parts => $parts // [$id], pid => $pid, tid => $tid}, $flags);
    }
}

# Use the optional XS backend when it is installed. This runs after every
# sub above is compiled, so the pure-Perl versions stay reachable as
# _pp_<name> for the XS code to call on debug reads.
my $BACKEND = 'PP';
unless (IS_WIN32 || $ENV{ATOMIC_PIPE_NO_XS}) {
    local $@;
    if (eval { require Atomic::Pipe::XS; 1 } && ($Atomic::Pipe::XS::ABI_VERSION // 0) == 1) {
        no strict 'refs';
        no warnings 'redefine';
        for my $name (qw/write_message write_burst flush read_message get_line_burst_or_data/) {
            *{"_pp_$name"} = \&{$name};
            *{$name} = \&{"Atomic::Pipe::XS::$name"};
        }
        $BACKEND = 'XS';
    }
}

sub BACKEND { $BACKEND }

1;

__END__

=pod

=encoding UTF-8

=head1 NAME

Atomic::Pipe - Send atomic messages from multiple writers across a POSIX pipe.

=head1 DESCRIPTION

Normally if you write to a pipe from multiple processes/threads, the messages
will come mixed together unpredictably. Some messages may be interrupted by
parts of messages from other writers. This module takes advantage of some POSIX
specifications to allow multiple writers to send arbitrary data down a pipe in
atomic chunks to avoid the issue.

B<NOTE:> This only works for POSIX compliant pipes on POSIX compliant systems.
Also some features may not be available on older systems, or some platforms.

Also: L<https://man7.org/linux/man-pages/man7/pipe.7.html>

    POSIX.1 says that write(2)s of less than PIPE_BUF bytes must be
    atomic: the output data is written to the pipe as a contiguous
    sequence.  Writes of more than PIPE_BUF bytes may be nonatomic: the
    kernel may interleave the data with data written by other processes.
    POSIX.1 requires PIPE_BUF to be at least 512 bytes.  (On Linux,
    PIPE_BUF is 4096 bytes.) [...]

Under the hood this module will split your message into small sections of
slightly smaller than the PIPE_BUF limit. Each section is sent as 1 atomic
chunk with a 16 byte header consisting of four 32-bit fields: the process id it
came from, the thread id it came from, a chunk ID (in descending order, so if
there are 3 chunks the first will have id 2, the second 1, and the final chunk
is always 0 allowing a flush as it knows it is done) and the length of the data
section to follow.

B<NOTE:> Payloads are byte strings. If you have a wide-character (unicode)
string, encode it (e.g. with L<Encode/encode>) before passing it to
C<write_message()> or C<write_burst()>; decode on the read side.

On the receiving end this module will read chunks and re-assemble them based on
the header data. So the reader will always get complete messages. Note that
message order is not guaranteed when messages are sent from multiple processes
or threads. Though all messages from any given thread/process should be in
order.

=head1 SYNOPSIS

    use Atomic::Pipe;

    my ($r, $w) = Atomic::Pipe->pair;

    # Chunks will be set to the number of atomic chunks the message was split
    # into. It is fine to ignore the value returned, it will always be an
    # integer 1 or larger.
    my $chunks = $w->write_message("Hello");

    # $msg now contains "Hello";
    my $msg = $r->read_message;

    # Note, you can set the reader to be non-blocking:
    $r->blocking(0);

    # Writer too (but buffers unwritten items until your next write_burst(),
    # write_message(), or flush(), or will do a writing block when the pipe
    # instance is destroyed.
    $w->blocking(0);

    # $msg2 will be undef as no messages were sent, and blocking is turned off.
    my $msg2 = $r->read_message;

Fork example from tests:

    use Test2::V0;
    use Test2::Require::RealFork;
    use Test2::IPC;
    use Atomic::Pipe;

    my ($r, $w) = Atomic::Pipe->pair;

    # For simplicity
    $SIG{CHLD} = 'IGNORE';

    # Forks and runs your coderef, then exits.
    sub worker(&) { ... }

    worker { is($w->write_message("aa" x $w->PIPE_BUF), 3, "$$ Wrote 3 chunks") };
    worker { is($w->write_message("bb" x $w->PIPE_BUF), 3, "$$ Wrote 3 chunks") };
    worker { is($w->write_message("cc" x $w->PIPE_BUF), 3, "$$ Wrote 3 chunks") };

    my @messages = ();
    push @messages => $r->read_message for 1 .. 3;

    is(
        [sort @messages],
        [sort(('aa' x PIPE_BUF), ('bb' x PIPE_BUF), ('cc' x PIPE_BUF))],
        "Got all 3 long messages, not mangled or mixed, order not guaranteed"
    );

    done_testing;

Optional Zstd compression, only for messages too big for one atomic write
(the recommended way to use compression):

    my ($r, $w) = Atomic::Pipe->pair(compress_large_only => 1);

    # Fits in one atomic part: sent as-is, no compression cost.
    $w->write_message($small_payload);

    # Larger than one atomic part (4080 bytes on Linux by default): compressed
    # first, then split only if it is still too big.
    $w->write_message($big_payload);

    my $msg = $r->read_message;    # decompressed transparently when needed

Pass C<< compression_threshold => $bytes >> to use a different cut-off.

Or compress every burst and message (both ends must agree):

    my ($r, $w) = Atomic::Pipe->pair(compression => 'zstd');

See L</COMPRESSION> for details and options.

=head1 MIXED DATA MODE

Mixed data mode is a special use-case for Atomic::Pipe. In this mode the
assumption is that the writer end of the pipe uses the pipe as STDOUT or
STDERR, and as such a lot of random non-atomic prints can happen on the writer
end of the pipe. The special case is when you want to send atomic-chunks of
data inline with the random prints, and in the end extract the data from the
noise. The atomic nature of messages and bursts makes this possible.

Please note that mixed data mode makes use of 3 ASCII control characters:

=over 4

=item SHIFT OUT (^N or \x0E)

Used to start a burst

=item SHIFT IN (^O or \x0F)

Used to terminate a burst

=item DATA LINK ESCAPE (^P or \x10)

If this directly follows a SHIFT-OUT it marks the burst as being part of a
data-message.

=back

If the random prints include SHIFT OUT then they will confuse the read-side
parser and it will not be possible to extract data, in fact reading from the
pipe will become quite unpredictable. In practice this is unlikely to cause
issues, but printing a binary file or random noise could do it.

A burst may not include SHIFT IN as the SHIFT IN control+character marks the
end of a burst. A burst may also not start with the DATA LINK ESCAPE control
character as that is used to mark the start of a data-message.

data-messages may contain any data/characters/bytes as they messages include a
length so an embedded SHIFT IN will not terminate things early.

    # Create a pair in mixed-data mode
    my ($r, $w) = Atomic::Pipe->pair(mixed_data_mode => 1);

    # Open STDOUT to the write handle
    open(STDOUT, '>&', $w->{wh}) or die "Could not clone write handle: $!";

    # For sanity
    $wh->autoflush(1);

    print "A line!\n";

    print "Start a line ..."; # Note no "\n"

    # Any number of newlines is fine the message will send/receive as a whole.
    $w->write_burst("This is a burst message\n\n\n");

    # Data will be broken into atomic chunks and sent
    $w->write_message($data);

    print "... Finish the line we started earlier\n";

    my ($type, $data) = $r->get_line_burst_or_data;
    # Type: 'line'
    # Data: "A line!\n"

    ($type, $data) = $r->get_line_burst_or_data;
    # Type: 'burst'
    # Data: "This is a burst message\n\n\n"

    ($type, $data) = $r->get_line_burst_or_data;
    # Type: 'message'
    # Data: $data

    ($type, $data) = $r->get_line_burst_or_data;
    # Type: 'line'
    # Data: "Start a line ...... Finish the line we started earlier\n"

    # mixed-data mode is always non-blocking
    ($type, $data) = $r->get_line_burst_or_data;
    # Type: undef
    # Data: undef

You can also turn mixed-data mode after construction, but you must do so on both ends:

    $r->set_mixed_data_mode();
    $w->set_mixed_data_mode();

Doing so will make the pipe non-blocking, and will make all bursts/messages
include the necessary control characters.

=head1 COMPRESSION

C<Atomic::Pipe> can transparently compress B<bursts> and B<messages> (including
in mixed-data mode) with Zstandard. Plain C<print $wh ...> traffic is B<not>
compressed. Both ends of the pipe must be configured the same way; mismatch
produces protocol errors (or, in the case of mismatched dictionaries, silent
corruption -- see L</"Custom dictionary"> below).

Requires L<Compress::Zstd> (a soft / recommended dependency, loaded only when
compression is enabled).

=head2 Constructor options

All constructors (C<new>, C<pair>, C<from_fh>, C<from_fd>, C<read_fifo>,
C<write_fifo>) accept:

=over 4

=item compression => 'zstd'

Enable Zstd compression. Currently C<'zstd'> is the only supported algorithm;
any other value croaks at construction.

=item compression_level => $level

Zstd compression level, defaults to 3. Only meaningful when C<compression> is
enabled.

=item compression_dictionary => $bytes

Optional shared Zstd dictionary, supplied as raw bytes. Both ends must use the
same dictionary content. Mutually exclusive with C<compression_dictionary_file>.

=item compression_dictionary_file => $path

Same as C<compression_dictionary> but loaded from a file via
L<Compress::Zstd::CompressionDictionary/new_from_file>. The file is read on
demand.

=item keep_compressed => $bool

When set together with C<compression>, reads expose the on-wire compressed
bytes alongside the decompressed payload. See L<< read_message|/"$msg = $p->read_message" >> and
L<< get_line_burst_or_data|/"($type, $data) = $r->get_line_burst_or_data()" >> for the exact return-shape changes. Has no effect
without C<compression>.

Under L</compress_large_only> only messages that were actually compressed
report a compressed form; messages sent plain return just the payload.

=item compress_large_only => $bool

Compress only messages too big for one atomic part, and send the rest plain.
Turns on C<< compression => 'zstd' >> when no C<compression> is given, so this
one option is all most users need. See L</"Compressing only large messages">.

=item compression_threshold => $bytes

B<Optional.> Messages longer than C<$bytes> are compressed.

B<Default:> the largest payload that fits in one atomic part, C<PIPE_BUF>
minus framing. That is B<4080 bytes> on Linux (4077 in mixed-data mode), so
exactly the messages that would otherwise be split get compressed.

C<0> compresses every message that compression makes smaller. Unlike plain
C<compression>, this still uses the flagged format, so incompressible
messages go out as-is.

Setting this also turns on C<compress_large_only> (and compression). The
L</compression_threshold> accessor reports the threshold in use.

=back

=head2 Compressing only large messages

With plain C<compression> every burst and message is compressed. For small
messages that is pure CPU cost: they already fit in one atomic write, and
decompressing on a single reader is slower than reading them as-is.
C<compress_large_only> compresses a message only when it is longer than
L</compression_threshold>, and only keeps the compressed form when it is
actually smaller (already-compressed or random payloads go out plain).

    my ($r, $w) = Atomic::Pipe->pair(compress_large_only => 1);

That is the whole setup. It turns on zstd and uses the default threshold:

=over 4

=item *

A message that fits in one atomic part (up to 4080 bytes on Linux, 4077 in
mixed-data mode) is sent as-is.

=item *

A larger message is compressed first, then split into parts only if it is
still too big for one.

=item *

If compressing does not make it smaller, it is sent as-is (and split as
usual).

=back

To use a different cut-off:

    my ($r, $w) = Atomic::Pipe->pair(compression_threshold => 16_384);

Each compressed message is marked by the high bit of the part-size field in
its headers, so the reader knows which messages to decompress. Consequences:

=over 4

=item *

B<Mixing versions is not supported.> Both ends must run this version or
later. An older reader takes the flagged size field as a ~2 GB part: on a
plain pipe it stalls until EOF and then throws C<EOF before end of message>,
and on a FIFO that stays open it hangs forever with no error. Atomic::Pipe is
almost always used between forked processes running the same code, so this
should not come up; just don't enable C<compress_large_only> on a writer that
older readers consume.

=item *

Configure C<compress_large_only> on the reader too (or leave compression off
there, see the next point). A reader with plain C<compression> and no
C<compress_large_only> still tries to decompress every unflagged message.

=item *

A reader without C<compression> configured still decompresses flagged
messages, as long as L<Compress::Zstd> is installed. A custom dictionary must
still be configured on both ends.

=item *

Bursts (L<< write_burst|/"$undef_or_true = $p->write_burst($data)" >>) are never compressed in this mode, and the reader
does not try to decompress them.

=item *

With C<keep_compressed>, only messages that were sent compressed report a
compressed form.

=back

Plain C<compression> without C<compress_large_only> keeps the original wire
format, so it stays compatible with older versions.

=head2 Custom dictionary

Custom Zstd dictionaries can dramatically reduce frame size for small,
repetitive payloads. Either form (bytes or file) may be supplied at
construction or via L<< set_compression_dictionary|/"$p->set_compression_dictionary($bytes)" >> /
L<< set_compression_dictionary_file|/"$p->set_compression_dictionary_file($path)" >>.

B<Caveat:> raw zstd dictionaries do not embed a dict-ID. As a result a
B<mismatched> peer dictionary will silently decode to garbage rather than
fail. (Hard frame corruption -- truncated or invalid frames -- still raises
fatally.) Both ends must agree on byte-identical dictionary content.

=head2 Performance

Compression trades CPU for wire size. Whether it is also faster depends on
where the bottleneck is:

=over 4

=item *

B<Small messages> (that already fit in one atomic part) are always faster
plain. Compressing them only adds work on both ends.

=item *

B<Large messages with one writer> are also faster plain: the reader does the
same work either way, and decompression is extra.

=item *

B<Large messages from many writers into one reader> can be faster compressed
in mixed-data mode, where each part costs the reader more. Compression runs in
parallel in the writers, decompression is cheap, and the reader handles fewer
parts. This is the case L</compress_large_only> is for. With plain
C<read_message> the reader is fast enough that plain still wins.

=back

Versions before 0.033 had a reader bug that made reading large streams
quadratic, especially in mixed-data mode. Compression shrank the stream and so
hid most of it, which is why older versions of this documentation reported
compression as up to ~1000x faster. That advice no longer applies.

The kernel pipe buffer size (see L<< resize|/"$p->resize($bytes)" >>) has little effect on throughput.

=head3 Benchmark: streaming JSON objects

From C<bench/zstd_compression.pl> in the distribution: one writer, one reader,
mixed-data mode, 100 MB of synthetic JSON objects of 187 .. 10000 bytes
(average ~5.1 KB, so most are larger than C<PIPE_BUF>), 1 MB pipe:

  mode        raw MB/s   wire MB    ratio
  plain         530.70    100.00       -
  L-3           276.39     35.61    2.81x
  L1            240.18     30.56    3.27x
  L3 (def)      208.35     30.25    3.31x
  large-only    244.90     40.67    2.46x

("large-only" is C<compress_large_only> at the default threshold and level.)

A separate run with 1 and 8 writers into one reader, MB/s. Large messages are
~1.6 MB:

  large messages        plain    zstd   large-only
  1 writer, mixed         883     482          503
  1 writer, read_msg     1337     530          520
  8 writers, mixed        878    1143         1112
  8 writers, read_msg    1339    1148         1171

Small messages are ~1.2 KB, so large-only sends them all plain:

  small messages        plain    zstd   large-only
  1 writer, mixed         359     121          335
  1 writer, read_msg      555     129          477
  8 writers, mixed        344     119          334
  8 writers, read_msg     649     140          587

=head3 Practical guidance

=over 4

=item *

Leave compression off unless wire size matters, or many writers feed one
reader with large messages in mixed-data mode. With one writer, compression
of any kind is slower: about half the speed for large messages.

=item *

A reader that is slowed down by other work (for example, it writes every
message to a database) gains nothing from compression either; the pipe is not
its bottleneck.

=item *

If you do enable it, prefer L</compress_large_only> over plain
C<compression>: small messages go out plain, so they keep their speed, and
large ones are compressed. With many writers it stays within about 15% of the
faster of plain and full compression in the runs above.

=item *

For JSON-like payloads, B<level 1> or the default B<level 3> are good
starting points. Levels above ~7 buy single-digit-percent ratio gains for
multi-x CPU cost; in an IPC path they are rarely worth it.

=item *

A custom dictionary (L</"Custom dictionary">) helps most when payloads are
small and share structure -- e.g. identical JSON keys across every message.

=back

These results depend heavily on payload entropy, CPU and topology. Re-run
C<bench/zstd_compression.pl> against a representative slice of your own data
before deciding.

=head1 METHODS

=head2 CLASS METHODS

=over 4

=item $bytes = Atomic::Pipe->PIPE_BUF

Get the maximum number of bytes for an atomic write to a pipe.

=item $bool = Atomic::Pipe->HAVE_IO_SELECT

True if L<IO::Select> is available on this system. When available, it is used by
default in C<fill_buffer()> to efficiently wait for pipe readability instead of
relying on blocking C<sysread()> with an EINTR retry loop.

=item ($r, $w) = Atomic::Pipe->pair

=item ($r, $w) = Atomic::Pipe->pair(%params)

Create a pipe, returns a list consisting of a reader and a writer.

All constructors accept the same optional C<%params>: the compression options
documented in L</COMPRESSION>, and C<< mixed_data_mode => 1 >> (see
L</"MIXED DATA MODE">).

=item $p = Atomic::Pipe->new

=item $p = Atomic::Pipe->new(%params)

If you really must have a C<new()> method it is here for you to abuse. The
returned pipe has both handles, it is your job to then turn it into 2 clones
one with the reader and one with the writer. It is also your job to make sure
you do not have too many handles floating around preventing an EOF.

=item $r = Atomic::Pipe->read_fifo($FIFO_PATH, %params)

=item $w = Atomic::Pipe->write_fifo($FIFO_PATH, %params)

These 2 constructors let you connect to a FIFO by filesystem path.

The interface difference (read_fifo and write_fifo vs specifying a mode) is
because the modes to use for fifo's are not obvious (C<< '+<' >> for reading).

B<NOTE:> THERE IS NO EOF for the read-end in the process that created the fifo.
You need to figure out when the last message is received on your own somehow.
If you use blocking reads in a loop with no loop exit condition then the loop
will never end even after all writers are gone.

=item $p = Atomic::Pipe->from_fh($fh, %params)

=item $p = Atomic::Pipe->from_fh($mode, $fh, %params)

Create an instance around an existing filehandle (A clone of the handle will be
made and kept internally).

This will fail if the handle is not a pipe.

If no mode is provided this constructor will determine the mode (reader or
writer) for you from the given handle. B<Note:> This works on linux, but not
BSD or Solaris, on most platforms your must provide a mode.

Valid modes:

=over 4

=item '>&'

Write-only.

=item '>&='

Write-only and reuse fileno.

=item '<&'

Read-only.

=item '<&='

Read-only and reuse fileno.

=back

=item $p = Atomic::Pipe->from_fd($mode, $fd, %params)

C<$fd> must be a file descriptor number.

This will fail if the fd is not a pipe.

You must specify one of these modes (as a string):

=over 4

=item '>&'

Write-only.

=item '>&='

Write-only and reuse fileno.

=item '<&'

Read-only.

=item '<&='

Read-only and reuse fileno.

=back

=back

=head2 OBJECT METHODS

=head3 PRIMARY INTERFACE

=over 4

=item $p->write_message($msg)

Send a message in atomic chunks.

=item $msg = $p->read_message

Get the next message. This will block until a message is received unless you
set C<< $p->blocking(0) >>. If blocking is turned off, and no message is ready,
this will return undef. This will also return undef when the pipe is closed
(EOF).

When C<compression> and C<keep_compressed> are both enabled, list-context calls
additionally return the raw on-wire compressed bytes:

    my ($message, $compressed) = $p->read_message;

In C<< debug => 1 >> mode the returned hashref gains a C<compressed> key
holding the raw compressed bytes. Scalar-context calls always return just the
decompressed message, regardless of C<keep_compressed>.

Under L</compress_large_only> only messages that were sent compressed carry
the extra value; plain messages return just the message.

=item $p->blocking($bool)

=item $bool = $p->blocking

Get/Set blocking status. This works on read and write handles. On writers this
will write as many chunks/bursts as it can, then buffer any remaining until
your next write_message(), write_burst(), or flush(), at which point it will
write as much as it can again. If the instance is garbage collected with
chunks/bursts in the buffer it will block until all can be written.

=item $bool = $p->pending_output

True if the pipe is a non-blocking writer and there is pending output waiting
for a flush (and for the pipe to have room for the new data).

=item $w->flush()

Write any buffered items. This is only useful on writers that are in
non-blocking mode, it is a no-op everywhere else.

=item $bool = $r->eof()

True if all writers are closed, and the buffers do not contain any usable data.

Usable data means raw data that has yet to be processed, complete messages, or
complete data bursts. Any of these can still be retrieved using
C<read_message()>, or C<get_line_burst_or_data()>.

=item $p->close

Close this end of the pipe (or both ends if this is not yet split into
reader/writer pairs).

If the writer has output buffered by non-blocking writes, it is flushed
(blocking) before the write handle is closed so the data is not lost. The
flush is skipped if the pipe already hit C<EPIPE> or is in an invalid state.

=item $undef_or_bytes = $p->fits_in_burst($data)

This will return C<undef> if the data DOES NOT fit in a burst. This will return
the size of the data in bytes if it will fit in a burst.

=item $undef_or_true = $p->write_burst($data)

Attempt to write C<$data> in a single atomic burst. If the data is too big to
write atomically this method will not write any data and will return C<undef>.
If the data does fit in an atomic write then a true value will be returned.

B<Note:> YOU MUST NOT USE C<read_message()> when writing bursts. This method
sends the data as-is with no data-header or modification. This method should be
used when the other side is reading the pipe directly without an Atomic::Pipe
on the receiving end.

The primary use case of this is if you have multiple writers sending short
plain-text messages that will not exceed the atomic pipe buffer limit (minimum
of 512 bytes on systems that support atomic pipes according to POSIX).

=item $fh = $p->rh

=item $fh = $p->wh

Get the read or write handles.

=item $read_size = $p->read_size()

=item $p->read_size($read_size)

Get/set the read size. This is how much data to ATTEMPT to read each time
C<fill_buffer()> is called. The default is 65,536 which is the default pipe
size on linux, though the value is hardcoded currently.

=item $bool = $p->use_io_select

=item $p->use_io_select($bool)

Get/Set whether this pipe instance uses L<IO::Select> for readability checks in
C<fill_buffer()>. When true (and IO::Select is available), C<fill_buffer()> uses
C<< IO::Select->can_read() >> to wait for data. When false, it falls back to a
blocking C<sysread()> with an EINTR retry loop.

Defaults to true if IO::Select is installed (false on Windows, where
C<PeekNamedPipe> is used instead). Can also be passed as a constructor
parameter, e.g. C<< Atomic::Pipe->pair(use_io_select => 0) >>.

=item $bytes = $p->fill_buffer

Read a chunk of data from the pipe and store it in the internal buffer. Bytes
read are returned. This is only useful if you want to pull data out of the pipe
(maybe to unblock the writer?) but do not want to process any of the data yet.

This is automatically called as needed by other methods, usually you do not
need to use it directly.

=back

=head3 RESIZING THE PIPE BUFFER

On some newer linux systems it is possible to get/set the pipe size. On
supported systems these allow you to do that, on other systems they are no-ops,
and any that return a value will return undef.

B<Note:> This has nothing to do with the similarly named C<PIPE_BUF> which
cannot be changed. This simply effects how much data can sit in a pipe before
the writers block, it does not effect the max size of atomic writes.

=over 4

=item $bytes = $p->size

Current size of the pipe buffer.

=item $bytes = $p->max_size

Maximum size the pipe buffer can be resized to. On Linux this is read from
C</proc/sys/fs/pipe-max-size>; on systems where it cannot be determined this
falls back to a conservative 1MB.

=item $p->resize($bytes)

Attempt to set the pipe size in bytes. It may not work, so check
C<< $p->size >>.

=item $p->resize_or_max($bytes)

Attempt to set the pipe to the specified size, but if the size is larger than
the maximum fall back to the maximum size instead.

=back

=head3 SPLITTING THE PIPE INTO READER AND WRITER

If you used C<< Atomic::Pipe->new() >> you need to now split the one object
into readers and writers. These help you do that.

=over 4

=item $bool = $p->is_reader

This returns true if this instance is ONLY a reader.

=item $p->is_writer

This returns true if this instance is ONLY a writer.

=item $p->clone_reader

This copies the object into a reader-only copy.

=item $p->clone_writer

This copies the object into a writer-only copy.

=item $p->reader

This turns the object into a reader-only. Note that if you have no
writer-copies then effectively makes it impossible to write to the pipe as you
cannot get a writer anymore.

Any output buffered by non-blocking writes is flushed (blocking) before the
write handle is closed.

=item $p->writer

This turns the object into a writer-only. Note that if you have no
reader-copies then effectively makes it impossible to read from the pipe as you
cannot get a reader anymore.

=back

=head3 MIXED DATA MODE METHODS

=over 4

=item $p->set_mixed_data_mode

Enable mixed-data mode. Also makes read-side non-blocking.

=item ($type, $data) = $r->get_line_burst_or_data()

=item ($type, $data) = $r->get_line_burst_or_data(peek_line => 1)

Get a line, a burst, or a message from the pipe. Always non-blocking, will
return C<< (undef, undef) >> if no complete line/burst/message is ready.

$type will be one of: C<undef>, C<'line'>, C<'burst'>, C<'message'>, or C<'peek'>.

$data will either be C<undef>, or a complete line, burst, message, or a buffered line that has no newline termination.

The C<peek_line> option, when true, will cause this to return C<'peek'> and a
buffered line not terminated by a newline, if such a line has been read and is
pending in the buffer. Calling this multiple times will return the same peek
line (and anything added to the buffer since the last read) until the buffer
reads a newline or hits EOF.

When C<compression> and C<keep_compressed> are both enabled, the C<burst> and
C<message> return paths additionally yield a C<< compressed => $raw_bytes >>
pair:

    (burst   => $decompressed, compressed => $raw)
    (message => $decompressed, compressed => $raw)

Under L</compress_large_only> bursts and plain messages never include a
C<compressed> key; only messages that were sent compressed do.

The C<line> and C<peek> paths never include a C<compressed> key. The 2-tuple
idiom

    my ($type, $data) = $p->get_line_burst_or_data;

remains valid; the extra elements are simply discarded.

=back

=head3 COMPRESSION METHODS

=over 4

=item $algo_or_undef = $p->compression

=item $level_or_undef = $p->compression_level

=item $bytes_or_undef = $p->compression_dictionary

=item $path_or_undef = $p->compression_dictionary_file

=item $bool = $p->keep_compressed

=item $bool = $p->compress_large_only

=item $bytes_or_undef = $p->compression_threshold

Read-only accessors for the corresponding compression settings. See
L</COMPRESSION>. C<compression_threshold> returns the threshold in use while
C<compress_large_only> is on, including the default (4080 bytes on Linux,
4077 in mixed-data mode), and undef when it is off.

=item $p->set_compression('zstd', $level)

=item $p->set_compression(undef)

Enable, change, or disable compression on an existing pipe. C<$level> is
optional; calling C<< $p->set_compression('zstd') >> with no level preserves
whatever level was previously set. To reset the level to its default, call
C<< $p->set_compression(undef) >> first (which clears compression, level,
and any cached compressors), then re-enable.

C<set_compression(undef)> does B<not> clear C<compression_dictionary> or
C<compression_dictionary_file>; the dictionary is preserved across
disable/re-enable. Use the dictionary setters to clear those slots.

=item $p->set_compression_dictionary($bytes)

=item $p->set_compression_dictionary(undef)

Set, replace, or clear the raw-bytes dictionary. Setting clears any
file-path dictionary (mutually exclusive). Cached preprocessed dictionaries
are rebuilt on next compress/decompress.

=item $p->set_compression_dictionary_file($path)

=item $p->set_compression_dictionary_file(undef)

Set, replace, or clear the file-path dictionary. Setting clears any
raw-bytes dictionary.

=item $p->set_keep_compressed($bool)

Toggle whether reads expose the raw compressed bytes alongside the
decompressed payload.

=item $p->set_compress_large_only($bool)

=item $p->set_compress_large_only(1, $threshold)

Turn L</"Compressing only large messages"> on or off. C<$threshold> is
optional; without it the default is used (one atomic part, 4080 bytes on
Linux). Turning it on enables C<zstd> compression if it is not already
enabled.

Turning it off undoes that: it clears the threshold, and if compression was
only on because of C<compress_large_only>, compression goes off too. If you
set C<compression> yourself, it stays on and the pipe goes back to
compressing every burst and message.

=back

=head1 SOURCE

The source code repository for Atomic-Pipe can be found at
L<http://github.com/exodist/Atomic-Pipe>.

=head1 MAINTAINERS

=over 4

=item Chad Granum E<lt>exodist@cpan.orgE<gt>

=back

=head1 AUTHORS

=over 4

=item Chad Granum E<lt>exodist@cpan.orgE<gt>

=back

=head1 COPYRIGHT

Copyright 2020 Chad Granum E<lt>exodist7@gmail.comE<gt>.

This program is free software; you can redistribute it and/or
modify it under the same terms as Perl itself.

See L<http://dev.perl.org/licenses/>

=cut
