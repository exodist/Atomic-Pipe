# TODO

Known issues and planned work. None is urgent.

## Mixed-mode lines that end in a lone `\r`

For each such line, the pure-Perl `get_line_burst_or_data()` searches the rest
of the buffer for the next `\n`. The buffer grows by at most 64 KiB for each
read, so a line costs about 1,000 CPU cycles more than one that ends in `\n`.
The XS code does not have this cost. A fix would remember the position of the
`\n` between lines.

## Windows support in Atomic::Pipe::XS

The owner wants this, as separate work. The C code only supports POSIX, so
Windows always uses the pure-Perl code. Nobody has tried to build the C code
there yet. A port needs:

- Another way to wait and read. `XS.xs` uses `poll()`, which Windows does not
  have for pipes. The pure-Perl code calls `PeekNamedPipe`.
- The Windows error codes for writes. A full pipe gives 28 (`ENOSPC`) instead of
  `EAGAIN`, and a closed reader gives 22 (`EINVAL`) instead of `EPIPE`.
- No more check for Windows in `XS/dist.ini`, or where `PP/lib/Atomic/Pipe.pm`
  loads the XS code.
- The full test suite on Windows. Test writers in several emulated forks too,
  because the reader tells messages apart by process and thread ID.

Measure the speed of both versions on Windows as well. Once a release works
there, IPC-Shepherd can require it on Windows too: remove the `isnt_os`
condition from its `dist.ini`, and change its documentation.
