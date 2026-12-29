# NAME

Atomic::Pipe::XS - Optional XS backend for Atomic::Pipe.

# DESCRIPTION

This distribution makes [Atomic::Pipe](https://metacpan.org/pod/Atomic%3A%3APipe) several times faster at reading and
writing small messages. When it is installed, Atomic::Pipe loads it and uses C
versions of its busiest methods: `write_message()`, `write_burst()`,
`fill_buffer()`, `read_message()`, and `get_line_burst_or_data()`. Nothing
about the API or the bytes on the pipe changes.

["XS ENHANCEMENTS" in Atomic::Pipe](https://metacpan.org/pod/Atomic%3A%3APipe#XS-ENHANCEMENTS) lists the cases where Atomic::Pipe uses its
pure-Perl code instead, such as on Windows. `read_message(debug => 1)`
always uses the pure-Perl code, and so does output that waits in the queue of a
non-blocking writer.

# SYNOPSIS

There is nothing to call. Install it and [Atomic::Pipe](https://metacpan.org/pod/Atomic%3A%3APipe) uses it.

    use Atomic::Pipe;
    print Atomic::Pipe->BACKEND, "\n";    # XS

# BENCHMARKS

These numbers come from one writer process and one reader on Linux, perl
5.44, with a 64 KB pipe. Each number is the median of three runs.

    Operation             Pure Perl         XS                Speedup
    message, 100 bytes    444,000/s         3,410,000/s       7.7x
    message, 16 KB        141,000/s         384,000/s         2.7x
    message, 1.6 MB       1,210/s           4,480/s           3.7x
    mixed, 100 B message  441,000/s         3,380,000/s       7.7x
    mixed, 100 B burst    480,000/s         4,400,000/s       9.2x
    mixed, 80 B line      2,100,000/s       5,780,000/s       2.7x

Messages of a few hundred bytes gain the most, because the pure-Perl cost
per message is mostly fixed overhead. Large messages are limited by copying
and by the pipe itself.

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
