# TODO

Known issues worth revisiting. None is urgent.

## Mixed-mode line splitting rescans in two cases

`get_line_burst_or_data()` in `PP/lib/Atomic/Pipe.pm` (and `mixed_step()` in
`XS/XS.xs`) is linear for text whose lines end in `\n`. Two inputs still
rescan the pending line buffer:

- **Lines that end in a lone `\r`.** For each such line the splitter searches
  ahead for the next `\n`, to the end of the buffer when there is none, so
  `\r`-only progress output rescans the buffer once per line. It is still about
  2x faster than before 0.034. A fix would remember the `\n` position between
  lines.
- **A long line with no terminator yet.** It is searched again on every call
  while it grows, so a long unterminated line read in many small pieces
  costs time quadratic in its length. The behavior predates 0.034.
