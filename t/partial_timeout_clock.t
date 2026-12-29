use Test2::V0;
use Atomic::Pipe;
use Time::HiRes ();

skip_all "Needs IO::Select" unless Atomic::Pipe->HAVE_IO_SELECT;
skip_all "Needs select() on pipes" if $^O eq 'MSWin32';

no warnings 'redefine';

{
    local *Time::HiRes::clock_gettime = sub (;$) { -1 };
    my $got;
    my $warnings = warnings { $got = Atomic::Pipe::_now() };
    ok($got > 0, "a monotonic clock that does not work is not used");
    is($warnings, [], "no warnings");
}

# The time that partial_timeout() works with, so this test does not wait
my $now;
*Atomic::Pipe::_now = sub { $now };

for my $mixed (0, 1) {
    my $mode = $mixed ? 'mixed data mode' : 'plain mode';
    my ($r, $w) = Atomic::Pipe->pair(mixed_data_mode => $mixed, read_blocking => 0, partial_timeout => 10);

    my $send = sub {
        my ($id, $data) = @_;
        my $header = pack('l2L2', 111, 0, $id, length($data) | ($id ? 0 : Atomic::Pipe::SIZE_CONT_FLAG()));
        syswrite($w->wh, ($mixed ? Atomic::Pipe::_message_head($header) : $header) . $data);
    };
    my $read = sub {
        my @got = eval { $mixed ? $r->get_line_burst_or_data : $r->read_message } or return $@;
        return ref $got[-1] ? $got[-1]->{reason} : $got[-1];
    };

    $now = 0;
    $send->(1, 'first part, ');
    is($read->(), '', "$mode: the first message is not complete");

    $now = 9;
    $send->(0, 'last part');
    $send->(1, 'next message, ');
    is($read->(), 'first part, last part', "$mode: the first message is complete after 9 seconds");
    is($read->(), '',                      "$mode: the second message is not complete");

    $now = 18;
    is($read->(), '', "$mode: the second message is not late after 9 seconds");

    $now = 20;
    like($read->(), qr/timed out waiting for the rest of the message/, "$mode: it is late after 10 seconds");
}

done_testing;
