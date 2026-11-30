applies: always
## 15. Seam files and Owns: (BH-6384)
- When a split has a contract child (C0) and later children, C0 creates one seam file per later child. A seam is an empty placeholder export that the shared code already imports (for example `ReviewAutonomy = () => null` or `EXTRA_BODIES = {}`). Each seam has a one-line comment that names its owner child (`<KEY>.<n>`).
- Each later child's plan edits only its own seam file(s), plus files that no other sibling of the same parent lists.
- A shared list is a registry folder with one file per entry. It is never an array that several children append to.
- When two children must edit the same existing file, the later one carries `DEPENDS: #<earlier> hard — same file <path>`. It does not take a parallel slot. In the decompose spec this is the `after` entry `"<position>: same file <path>"`.
- The filer writes `Owns: <path>, <path>` into each child body from the spec's `owns` field, after the footer. `bin/decompose-lint.sh` logs `DECOMPOSE_LINT owns-overlap <path> <A> <B>` to the split's `pipeline.log` when two children own the same path and the later one has no hard link to the earlier one. It is a warning, not a gate.
- `bin/hub-module-warn.sh` logs `HUB_MODULE <file> <n> tickets (<keys>)` to `logs/<project>.log` once a day per project, when 3 or more pre-planned tickets of the project plan an edit to one file that exists at HEAD. It is a signal to split the module, not a gate.
- The Verify list rule (a file the build only runs is not a planned path) is BH-6299, in `bin/planned-files.sh`.

