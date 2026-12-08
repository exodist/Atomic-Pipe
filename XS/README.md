# NAME

Atomic::Pipe::XS - Optional XS backend for Atomic::Pipe.

# DESCRIPTION

When this distribution is installed, [Atomic::Pipe](https://metacpan.org/pod/Atomic%3A%3APipe) loads it and uses C
versions of its busiest methods: `write_message()`, `write_burst()`,
`flush()`, `read_message()`, and `get_line_burst_or_data()`. Nothing about
the API or the bytes on the pipe changes. Small messages are several times
faster.

Pipes with compression enabled, and `read_message(debug => 1)`, still use
the pure-Perl code.

The backend is not used on Windows, or when the `ATOMIC_PIPE_NO_XS`
environment variable is true. `Atomic::Pipe->BACKEND` returns `'XS'` or
`'PP'` to say which is in use.

# SYNOPSIS

There is nothing to call. Install it and [Atomic::Pipe](https://metacpan.org/pod/Atomic%3A%3APipe) uses it.

    use Atomic::Pipe;
    print Atomic::Pipe->BACKEND, "\n";    # XS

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
