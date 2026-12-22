# AGENTS_OVERRIDE.md

This project's answers to the choices the universal agent rules deliberately
leave open, plus every deliberate departure from them.

Universal rules live in `~/projects/Agents` (see `AGENTS.md` for the clone
URL). Every project-local document already takes priority over shared rules;
this file keeps declarations and explicit overrides easy to find.

---

## Declarations

### Minimum Perl version

> **Minimum: 5.014000**

Applies to every dist in this repository. See `RULINGS.md`, "Minimum perl is
5.14 for both dists".

### Subroutine signatures

> **Policy: disabled**

> **Enabling pragma: not applicable**

Signatures need perl 5.36. Argument handling uses `@_`, as the existing code
does.

### POD placement

> **Layout: all at bottom**

Matches the existing code: one POD document under `__END__`.

### Test layout and provenance

> **Scheme: override, see below**

### perltidy

> **Config: shared**

The root `.perltidyrc` is the shared `templates/perltidyrc` and covers every
dist in the repository.

---

## Overrides

### Test layout

Universal: category directories plus `# Test origin:` headers, or a `t/AI/`
mirror tree.
Here: flat test directories with no origin headers. Tests shared by every
backend live in the root `t/` and are symlinked into each dist as
`t/shared`. Dist-specific tests live in that dist's own flat `t/`.
Reason: owner decision. The existing suite is flat and most files have mixed
human and AI history, so provenance is not tracked for this repository.

### Several distributions in one repository

Universal: one distribution per repository, with `dist.ini` at the root.
Here: each top-level dist directory (`PP/`, `XS/`) holds its own
`dist.ini`, `Changes`, and generated files. Run `dzil` and tests from inside
that directory. There is no root `Changes`, so `audit-project-wiring`
reports WIR001. The only Markdown file a dist gathers is the
`AI_AND_LLM_POLICY.md` symlink, which must ship, so `audit-dzil` reports
DZI201 and no `\.md$` exclusion is added.
Reason: owner decision, so the pure-Perl and XS implementations stay in sync
in one history.

---

## Prior rulings

Recorded in `RULINGS.md`, not here. This file holds declarations and
shared-rule overrides; a ruling is neither.
