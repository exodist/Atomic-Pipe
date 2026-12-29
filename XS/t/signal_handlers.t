use Test2::V0;

# Perl runs a deferred signal handler between two statements. Perl also calls
# DB::DB() between statements if $^P says so. This one calls $between before the
# Nth statement of the module's Perl code.
my ($countdown, $between) = (0);

BEGIN {
    $^P |= 0x02;
    $DB::single = 1;
    sub DB::DB { $between->() if caller eq 'Atomic::Pipe' && $countdown && !--$countdown }
}
use Atomic::Pipe;

# A signal handler can run while an XS method calls one of the module's Perl
# methods. This class calls $HANDLER in the methods that a read calls, so
# these tests need no signals.
package Handled::Pipe {
    use parent -norequire, 'Atomic::Pipe';
    our $HANDLER;
    sub handle { my $code = $HANDLER or return; undef $HANDLER; $code->() }

    sub fill_buffer { my $self = shift; my $got = $self->SUPER::fill_buffer; handle(); return $got }
    sub _assemble { my $self = shift; handle(); return $self->SUPER::_assemble(@_) }
}

for my $mixed (0, 1) {
    my $mode = $mixed ? 'mixed data mode' : 'plain mode';
    my $read = sub { my ($r) = @_; my @got = $mixed ? $r->get_line_burst_or_data : $r->read_message; return $got[-1] };

    # A new pipe, and the bytes that a writer sends for these messages
    my $setup = sub {
        my ($r, $w) = Handled::Pipe->pair(mixed_data_mode => $mixed);
        $r->blocking(0);
        $w->write_message($_) for @_;
        sysread($r->rh, my $bytes, 65536);
        return ($r, $w, $bytes);
    };

    subtest "$mode, the handler reads through the same object" => sub {
        my ($r, $w, $bytes) = $setup->('first', 'the second', 'third');
        syswrite($w->wh, substr($bytes, 0, $mixed ? 24 : 18, ''));    # the header, and part of the data
        $r->fill_buffer;
        syswrite($w->wh, $bytes);

        my $nested;
        $Handled::Pipe::HANDLER = sub { $nested = $read->($r) };
        is($read->($r), 'the second', 'a read whose handler took the first message gets the second');
        is($nested,     'first',      'the handler got the first');
        is($read->($r), 'third',      'the next read gets the third');

        # Without its first part, the long message goes through _assemble()
        ($r, $w, $bytes) = $setup->('x' x $r->PIPE_BUF, 'good', 'last');
        syswrite($w->wh, substr($bytes, $r->PIPE_BUF));
        $r->fill_buffer;

        $Handled::Pipe::HANDLER = sub { $nested = $read->($r) };
        my $lost = eval { $read->($r)->{reason} } // $@;
        like($lost, qr/the first part never arrived/, 'a damaged message is reported once');
        is($nested,     'good', 'the handler got the message after it');
        is($read->($r), 'last', 'the next read gets the last message');
        is($read->($r), undef,  'nothing else');
    };

    subtest "$mode, the handler reads between any two statements" => sub {
        my $big = 'x' x Atomic::Pipe->PIPE_BUF;    # two parts
        my (undef, undef, $bytes) = $setup->($big, 'hello');

        my (@wrong, $finished);
        for (my $statement = 1; !$finished; $statement++) {
            my ($r, $w) = Atomic::Pipe->pair(mixed_data_mode => $mixed, partial_timeout => 60, read_size => length($big) / 2);
            syswrite($w->wh, $bytes);
            $w->close;

            my @got;
            $between   = sub { push @got => $read->($r) };
            $countdown = $statement;
            push @got => eval { $read->($r) } // $@ for 1 .. 3;
            ($finished, $countdown) = ($countdown, 0);

            my $got = join ', ' => map { $_ eq $big ? 'big' : $_ } sort grep { length } @got;
            push @wrong => "statement $statement: got '$got'" unless $got eq 'hello, big';
        }
        is(\@wrong, [], 'each message arrives once');
    };
}

done_testing;
