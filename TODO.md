# TODO

Known issues worth revisiting. None is urgent.

## Mixed-mode lines that end in a lone `\r`

For each such line, the pure-Perl `get_line_burst_or_data()` searches the rest
of the buffer for the next `\n`. The buffer grows by at most 64 KiB for each
read, so a line costs about 1,000 CPU cycles more than one that ends in `\n`.
The XS code does not have this cost. A fix would remember the position of the
`\n` between lines.
