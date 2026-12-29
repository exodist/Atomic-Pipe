use Test2::V0;

# Atomic::Pipe tries to load modules that are optional. If one is missing, a
# __DIE__ hook of the program must not see that.
my @died;

BEGIN {
    delete $ENV{ATOMIC_PIPE_NO_XS};
    delete $INC{'IO/Select.pm'};
    unshift @INC => sub { die "$_[1] is not installed\n" if $_[1] =~ m{^(?:Atomic/Pipe/XS|IO/Select)\.pm$}; return };
    $SIG{__DIE__} = sub { push @died => @_ };
}
use Atomic::Pipe;
BEGIN { $SIG{__DIE__} = 'DEFAULT' }

is(Atomic::Pipe->BACKEND,        'PP', 'the module loads without Atomic::Pipe::XS');
is(Atomic::Pipe->HAVE_IO_SELECT, 0,    'the module loads without IO::Select');
is(\@died,                       [],   'the __DIE__ hook did not run');

done_testing;
