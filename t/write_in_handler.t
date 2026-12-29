use Test2::V0;

# Perl runs a deferred signal handler between two statements. Perl also calls
# DB::DB() between statements if $^P says so. So this test needs no signals:
# DB::DB() calls $handler before the Nth statement of the module, for every N.
my ($countdown, $handler) = (0);

BEGIN {
    $^P |= 0x02;
    $DB::single = 1;
    sub DB::DB { $handler->() if caller eq 'Atomic::Pipe' && $countdown && !--$countdown }
}
use Atomic::Pipe;

# A signal handler writes to the pipe that the main program is writing to.
for my $method (qw/write_message write_burst/) {
    my (@wrong, $finished);
    for (my $statement = 1; !$finished; $statement++) {
        my ($r, $w) = Atomic::Pipe->pair(mixed_data_mode => 1);
        $handler   = sub { $w->write_message('handler') };
        $countdown = $statement;
        $w->$method('main');
        ($finished, $countdown) = ($countdown, 0);
        push @wrong => "statement $statement: output is still queued" if $w->pending_output;
        $w->close;

        my @got;
        while (my ($type, $data) = $r->get_line_burst_or_data) { push @got => $data }
        my $got = join ' ' => sort @got;
        push @wrong => "statement $statement: got '$got'" if $got ne ($finished ? 'main' : 'handler main');
    }
    is(\@wrong, [], "both messages arrive once, and none stays in the queue ($method)");
}

done_testing;
