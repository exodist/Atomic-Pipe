use Test2::V0;
use Test2::Util qw/CAN_REALLY_FORK/;
use Time::HiRes qw/alarm/;
use POSIX ();

# Perl runs a deferred signal handler between two statements. Perl also calls
# DB::DB() between statements if $^P says so. The last part of this test uses
# that: DB::DB() calls $handler before the Nth statement of the module, for
# every N.
my ($countdown, $handler) = (0);

BEGIN {
    $^P |= 0x02;
    $DB::single = 1;
    sub DB::DB { $handler->() if caller eq 'Atomic::Pipe' && $countdown && !--$countdown }
}
use Atomic::Pipe;

skip_all "Needs a real fork() and alarm()" unless CAN_REALLY_FORK && $^O ne 'MSWin32';

# A signal handler forks while a write waits for room in the pipe. The parent
# sends its message, so the child must not send it too. The child can send a
# message of its own. The timer repeats, because a signal that comes just before
# a system call does not interrupt it.
for my $case ('writes and exits', 'writes and returns', 'returns') {
    subtest "the child $case" => sub {
        my ($r, $w) = Atomic::Pipe->pair;
        # size() is undef where the OS cannot report the pipe size (F_GETPIPE_SZ).
        my $big = 'x' x (8 * ($r->size || 65536));
        pipe(my $forked, my $tell) or die "Could not create a pipe: $!";

        my $pid = fork // die "Could not fork: $!";
        unless ($pid) {
            $r->close;
            my $child;
            local $SIG{ALRM} = sub {
                return unless $w->pending_output;    # the write has not started yet
                alarm 0;
                $child = fork // die "Could not fork: $!";
                syswrite($tell, 'x');
                $w->write_message('from the child') if !$child && $case =~ m/writes/;
                POSIX::_exit(0)                     if !$child && $case =~ m/exits/;
            };
            alarm 0.2, 0.2;
            $w->write_message($big);
            waitpid($child, 0) if $child;
            POSIX::_exit(defined($child) ? 0 : 1);
        }
        $w->close;
        close($tell);

        # Make no room in the pipe before both processes go on.
        sysread($forked, my $byte, 1) for 1 .. 2;

        my @got;
        my $ok = eval {
            while (defined(my $msg = $r->read_message)) { push @got => $msg eq $big ? 'big' : $msg }
            1;
        };
        ok($ok, 'no message was damaged') or diag($@);
        is([sort @got], ['big', $case =~ m/writes/ ? 'from the child' : ()], 'each message arrived once');

        $r->close;    # ends a writer that still waits for room
        waitpid($pid, 0);
        is($?, 0, 'the handler ran during the write');
    };
}

# The same for a write that does not wait
for my $case ('writes and returns', 'returns') {
    my (@wrong, $finished);
    for (my $statement = 1; !$finished; $statement++) {
        my ($r, $w) = Atomic::Pipe->pair;
        my $big = 'x' x $w->PIPE_BUF;    # two parts
        my ($child, $queued);
        $handler = sub {
            $queued = $w->pending_output;
            $child  = fork // die "Could not fork: $!";
            $w->write_message('from the child') if !$child && $case =~ m/writes/;
        };
        $countdown = $statement;
        $w->write_message($big);
        POSIX::_exit(0) if defined($child) && !$child;
        ($finished, $countdown) = ($countdown, 0);
        $w->close;

        my @got;
        eval {
            while (defined(my $msg = $r->read_message)) { push @got => $msg eq $big ? 'big' : $msg }
            1;
        } or push @got => $@;
        waitpid($child, 0) if $child;

        # A child that was forked before the message was queued may send its own copy.
        my $got  = join ', ' => sort @got;
        my $want = join ', ' => 'big', $child && $case =~ m/writes/ ? 'from the child' : ();
        push @wrong => "statement $statement: got '$got'" unless $got eq $want || (!$queued && $got eq "big, $want");
    }
    is(\@wrong, [], "the child $case, between any two statements: each message arrived once");
}

# The pipe is full, so the child cannot send its message yet. The message must
# still be queued after the child has returned into the write of its parent.
{
    my (@wrong, $finished);
    for (my $statement = 1; !$finished; $statement++) {
        my ($r, $w) = Atomic::Pipe->pair;
        $w->write_blocking(0);
        $w->write_message('p' x 2000) until $w->pending_output;
        pipe(my $written, my $tell) or die "Could not create a pipe: $!";

        my $child;
        $handler = sub {
            local $!;    # perl does this for a signal handler
            $child = fork // die "Could not fork: $!";
            return sysread($written, my $byte, 1) if $child;    # make no room before the child writes
            $w->write_message('c' x 2000);
            syswrite($tell, 'x');
        };
        $countdown = $statement;
        $w->write_message('p' x 2000);
        if (defined($child) && !$child) {
            $w->flush(blocking => 1);
            POSIX::_exit(0);
        }
        ($finished, $countdown) = ($countdown, 0);

        while ($w->pending_output) { $r->fill_buffer; $w->flush }
        $w->close;
        my $from_child = 0;
        while (defined(my $msg = $r->read_message)) { $from_child++ if $msg =~ m/c/ }
        waitpid($child, 0) if $child;
        push @wrong => $statement if $child && $from_child != 1;
    }
    is(\@wrong, [], "the child's message arrived once, no matter before which statement the handler ran");
}

# The handler runs while flush() sends the last of the older output. The child
# writes until its own output has to wait, and then closes the pipe.
{
    my (@wrong, $finished);
    for (my $statement = 1; !$finished; $statement++) {
        my ($r, $w) = Atomic::Pipe->pair(read_blocking => 0, write_blocking => 0);
        $w->write_message('p' x 2000) until $w->pending_output;
        1 while $r->fill_buffer;
        pipe(my $written, my $tell) or die "Could not create a pipe: $!";

        my ($child, $sent);
        $handler = sub {
            local $!;    # perl does this for a signal handler
            $child = fork // die "Could not fork: $!";
            return sysread($written, $sent, 4) if $child;
            alarm 20;    # do not hang if close() never ends
            my $count = 0;
            do { $w->write_message('c' x 2000); $count++ } until $w->pending_output;
            syswrite($tell, pack('N', $count));
            $w->close;
            POSIX::_exit(0);
        };
        $countdown = $statement;
        $w->flush;
        ($finished, $countdown) = ($countdown, 0);
        while ($w->pending_output) { $r->fill_buffer; $w->flush }
        $w->close;
        next unless $child;

        $r->read_blocking(1);
        my $from_child = 0;
        while (defined(my $msg = $r->read_message)) { $from_child++ if $msg =~ m/c/ }
        waitpid($child, 0);
        push @wrong => $statement if $from_child != unpack('N', $sent);
    }
    is(\@wrong, [], "all messages of the child arrived, no matter before which statement of flush() the handler ran");
}

done_testing;
