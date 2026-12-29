# Reviewing Grease D compatibility on Linux

These are historical comparison results from December 2026. The [December 27 report](Grease-D-audit.html) records the four discrepancies that remained after the inherited comparison. [Grease-D-probes.grease](Grease-D-probes.grease) runs each additional test in a separate process. It expects the absolute path of the interpreter followed by the absolute path of the Oils checkout. Use disposable directories for the tests.

The [individual cases](grease-d-4e53763-cases.tsv) identify the exact builds. Their 1,163 YSH rows are separate from the 2,760 OSH rows. A passing YSH comparison says nothing about a case both interpreters failed.

[December 23 results](december-23/dispatch/results.tsv) show why the comparison must check whether a file was created. The [driver](december-23/proofs/dispatch.grease) uses absolute paths to the Python reference, the previous and current D executables and a new output directory. The [revision list](december-23/inspection/revisions.txt) gives the Grease, Oils and Cat Food identities, in that order. The earlier Grease executable came from revision 11617fc340ac84b875bc290c99b24ac865a6ef1b.
