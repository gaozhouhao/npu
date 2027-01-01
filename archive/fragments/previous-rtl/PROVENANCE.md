# Queue5 source transcripts

These partial snapshots were transcribed from historical tool output and edits. No original file hashes were available for a byte-level comparison. SHA256SUMS covers the current transcriptions only.

* `fp16/` contains full-file reads during FP16 integration. The PE file combines a read with the subsequent split-shift edit.
* `int8-snapshot/` contains reads from before FP16 work. Files with matching paths in the two snapshots refer to different stages of development.
* `status-list.txt` records the pre-FP16 working tree on `explore/flexcross-program`.
* `pe-test-snapshot/` is the initial standalone test wrapper from the PE edit. Further tests for floating-point packing and addition were added later elsewhere. This early wrapper may be incompatible with the later test harness.

The original worktree was based on `d2f78035d58b7c495c086f0ab002cc66a12d2a98`. These sets are incomplete and were not built as independent projects.
