use Test2::V0;
use Atomic::Pipe;

# An error names the line of the program that made the wrong call, not a line
# of the module.
sub names_this_line {
    my ($code, $text, $name) = @_;
    my (undef, $file, $line) = caller;
    like(dies { $code->() }, qr/^\Q$text\E.* at \Q$file\E line $line\b/, $name);
}

my ($r, $w) = Atomic::Pipe->pair;
names_this_line(sub { $w->read_message }, 'Not a read handle', 'read_message() on a writer');
names_this_line(sub { $w->fill_buffer },  'Not a read handle', 'fill_buffer() on a writer');
names_this_line(sub { $w->clone_reader }, 'Not a reader',      'clone_reader() on a writer');
names_this_line(sub { $r->clone_writer }, 'Not a writer',      'clone_writer() on a reader');

unless ($^O eq 'MSWin32') {
    local $SIG{__WARN__} = sub { };    # perl warns about the closed handle
    close($w->wh);
    names_this_line(sub { $w->blocking(0) }, 'Could not read the blocking mode: ', 'blocking() on a closed handle');
}

$w->close;
if (defined &Fcntl::F_GETPIPE_SZ) {
    names_this_line(sub { $w->size },         'The pipe is closed', 'size() after close()');
    names_this_line(sub { $w->resize(4096) }, 'The pipe is closed', 'resize() after close()');
}

done_testing;
