# PEMapper — Issues

IRIS / Slurm / RHEL 8. Slurm only; a scheduler-agnostic build is out of
scope.

- Architecture, conventions, the `QRUN` contract: `CLAUDE.md`
- What changed, per release: `CHANGELOG.md`
- Tool and reference versions: `VERSIONS.md`
- Measured cluster facts, probes, validation runs: `docs/IRIS_CLUSTER_INFO.md`
- How the LSF → Slurm port was done: `docs/LSF_SLURM_PORT.md`

None of it is repeated here.

## Open

**#3 Archived `human_b37+mm10` config not repointed** · `enhancement`
`wontfix?` — `lib/genomes/IRIS/human_b37+mm10` still points at the dead
`/juno/bic/depot`. Repointing is a data task: check that a b37+mm10
hybrid exists in the IRIS tree with a 0.7.19 bwa index. The archived
`lib/genomes/IRIS/human_GRCh38` is redundant: the live
`lib/genomes/human_GRCh38` is the same GDC build. `mouse_GRCm38` is
**dead, not deferred**: GRCm38 is absent from the IRIS tree,
`M.musculus/GRCm39` replaced it.

**#4 `doRNAQC.sh` unported** · `enhancement` `low` — Guarded: prints what is
broken and exits 0 (`012019d`). Standalone helper, not called by `pipe.sh`.
Reviving needs refFlat repointed at `/data1/core001/rsrc`, a replacement for
`~/Code/Gist/getGenomeBuild.sh`, and its two `bsub` calls converted to
`QRUN`. Nobody is asking for it.

**#5 `picardV2` and `picard.local` are duplicates** · `cleanup` `low` —
Byte-identical bar two blank lines since the LSF branch came out (`f8a08bb`).
`pipe.sh` has five live call sites: `picard.local` for
AddOrReplaceReadGroups, MergeSamFiles and CollectAlignmentSummaryMetrics,
`picardV2` for CollectInsertSizeMetrics and MarkDuplicates.
`bin/downsampleBam.sh` and the disabled `doRNAQC.sh` also call
`picard.local`. Keeping `picard.local` means changing only the two
`picardV2` calls, removing `bin/picardV2`, and updating the
`bin/picardJvm.sh` header and `CLAUDE.md`. Easy, but not worth the risk
near a tag.

**#6 No real max-RSS measurement** · `enhancement` `low` — Would need a
`getrusage(RUSAGE_CHILDREN)` shim in the job wrapper emitting
`#PEMAP_MAXRSS_KB=` beside `#PEMAP_EXIT=`. Nothing needs it until someone
wants to trim a `VMEM`. See #8.

**#11 `runStats.sh` name match is weak for per-sample steps** · `bug`
`low` — To survive Slurm job-id reuse, `runStats.sh` keeps a sacct record
only when its `JobName` equals the `jobs.tsv` name. The per-pair steps
carry a UUID, but `__04__MERGE`, `__05__*`, `__06__POST` and
`__07b_CLEANUP` are named `<TAG>_<PID>_<SAMPLE>__<step>`. A purged id
reused by another PEMapper run of the same sample whose `pipe.sh` had the
same PID would still match. Rare, since both the id and the PID must
repeat. Fix: also match sacct `Submit` time against the run directory's
`<DTS>` prefix. `checkRun.sh` has no name match at all (see `CLAUDE.md`,
"Time classes and run statistics").

**#12 No error check on the `stat -L` pair-size calls** · `cleanup`
`low` — `pipe.sh` sizes each pair with `$(stat -L -c %s ...)` inside
`$(( ))`. If `stat` fails, the result is a bash arithmetic error rather
than a FATAL message. Unlikely in practice: a missing R1 or R2 is
already fatal earlier in the loop.

**#13 `checkRun.sh` has no guard against reused job ids** · `bug`
`medium` — It queries `sacct -X -j` with the `jobs.tsv` ids and takes
whatever record comes back. Once sacct purges a run, those ids can
belong to another user's jobs (seen 2026-12-11 on the 2026-09-02 HCC9_T
run), so checking an old run can report a stranger's job state. Fix:
the same `-D` plus `JobName` match `runStats.sh` uses; better, move the
sacct query into one helper both scripts source so they cannot drift.

**#14 A walltime kill does not suggest `-L`** · `enhancement` `low` —
With the heavy steps in the 2:55 `MEDIUM` class by default, a sample
that is small on disk but slow (WGS split into many small pairs, a
slow genome) can hit the limit. `checkRun.sh` reports `TIMEOUT` but
does not say what to do. Print "rerun with -L" under a `TIMEOUT`
failure.

## Closed as by-design — do not "fix"

**#7 `07a` `rm -rf $SCRATCH` stays commented out** — per user, for the port's
duration; keeping intermediates makes failures debuggable. Re-enabling needs
`HOLD $MERGE_ID` as written. `07b` (pre-MD BAM/BAI) stays active.

**#8 `sacct MaxRSS` is not a memory measurement here** —
`jobacct_gather/cgroup` counts page cache, so it tracks I/O volume clipped at
`--mem`. **Never trim a `VMEM` on it.** Evidence and per-step numbers:
`docs/IRIS_CLUSTER_INFO.md`.

**#9 picard GC caps stay static** — `-XX:ParallelGCThreads=2
-XX:ConcGCThreads=2` in `bin/picardJvm.sh`. Java 23 derives the same 2 from
the cgroup, so they look redundant; they are not. Deriving from
`SLURM_CPUS_PER_TASK` is worse — unset, it falls through to the node's core
count.

**#10 `__08__STATUS` holds on every job id** (~`3N+7` for N pairs) — fine at
tested sizes. If a huge sample ever hits a dependency-string limit, holding
the leaf jobs only is equivalent, since `--kill-on-invalid-dep` makes leaves
terminal.

## Closed — port work

`bin/slurm.sh` Slurm backend + `QRUN` · dependency rework to explicit job ids
· run-status reporting (`jobs.tsv`, `sacct`, `#PEMAP_EXIT=` trailer,
`checkRun.sh`, `__08__STATUS`) · exit-status hygiene in `clipAdapters.sh` and
`transposeASMetrics.sh` · Python 2 → 3 (`getReadLength.py`, `transpose.py`) ·
`bin/bwa` dangling symlink → 0.7.19 · `SAMPLEDIRS` absolutized · `MINLENGTH`
per-pair · `PEMAP_SCRATCH_ROOT` default · picard `TMP_DIR` → `/localscratch`
· JVM heap derived from `SLURM_MEM_PER_NODE` (`5c2c973`) · `squeue` throttle
in `runPEMapperMultiDirectories.sh` · genome configs repointed (`169ec88`,
`550b963`, `d02c9a5`) · `.R1.` rename anchored on suffix (`a22e67e`) ·
`pipe.sh -g` skips archive dirs (`a9732d4`) · dead LSF/SGE code to
`bin/attic` (`7704c7a`, `ca53e56`) · `picardV2` LSF branch dropped
(`f8a08bb`).

## Closed — feat/walltime-01

**#1 `.R1.` FASTQ names** — Two bugs found and fixed. The rename `case`
tested the whole path, so a dot-named file in a bcl2fastq `Sample_R1_...`
folder took the `_R1_` branch and aborted; it now tests the file name.
The `find` pattern needed a character between `R1.` and `.fastq.gz`, so
`<name>.R1.fastq.gz` was never found; a second `-name` now catches it.
Verified with `PEMAP_DRYRUN=1` on `s1.R1.fastq.gz` and
`s2.R1.L002.fastq.gz` in a `Sample_R1_FP` folder; set01 (`_R1_`) gives
the same 17 pairs as before.
