# TODO

Known issues and planned work. None is urgent.

## Mixed-mode lines that end in a lone `\r`

For each such line, the pure-Perl `get_line_burst_or_data()` searches the rest
of the buffer for the next `\n`. The buffer grows by at most 64 KiB for each
read, so a line costs about 1,000 CPU cycles more than one that ends in `\n`.
The XS code does not have this cost. A fix would remember the position of the
`\n` between lines.

## Larger pipes on Windows

Perl's `pipe()` makes a pipe that holds only 512 bytes on Windows, so a writer
waits after a few messages. With two processes and messages of 100 bytes, the XS
code then reaches about 170,000 messages for each second, and the pure-Perl code
about 240,000. In the other cases measured, XS was 1.5 to 4 times as fast.
`pair()` could call `CreatePipe` with a larger size. Nobody has tried that yet.
