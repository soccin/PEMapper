#!/bin/bash

#
# runStats.sh -- input size and run time of every job in PEMapper runs,
# one row per job, for tuning the MEDIUM/LONG size thresholds in pipe.sh.
#
# usage:
#   runStats.sh                  every run under ./SLURM.PEMAP
#   runStats.sh RUNDIR ...       the named run directories
#   runStats.sh SLURM.PEMAP      every run under a parent directory
#   runStats.sh -o FILE ...      write the table to FILE as well as stdout
#
# The __08__STATUS job runs it on its own run and writes
# out___*/<genome>/<sample>/RUNSTATS.tsv. To pool a batch:
#
#   awk 'NR==1 || FNR>1' out___*/*/*/RUNSTATS.tsv
#
# Columns, tab separated, one header line:
#
#   RUN            run directory name under SLURM.PEMAP
#   SAMPLE         from RUNINFO
#   GENOME         from RUNINFO, basename of the genome config
#   STEP           job name less the run tag and the per-pair uuid:
#                  MAP_01 clip, MAP_02 bwa, MAP_03 read-group sort,
#                  04__MERGE, 05__STATS.as, 05__STATS (insert size),
#                  05__MD, 06__POST, 07b_CLEANUP. No 05__MD or
#                  07b_CLEANUP rows for a run with pipe.sh -D|--skip-md
#   JOBID
#   CLASS          SHORT, MEDIUM or LONG, as pipe.sh chose it
#   INPUT_BYTES    gzipped FASTQ bytes the class was chosen from: R1+R2
#                  of the pair for MAP_*, the whole sample otherwise
#   PARTITION      from sacct, as are the rest
#   TIMELIMIT_MIN
#   NCPU
#   REQMEM_MB
#   ELAPSED_SEC
#   MAXRSS_MB      from the .batch step. Not a memory measurement on
#                  IRIS: jobacct_gather/cgroup counts page cache, so it
#                  tracks I/O volume clipped at --mem. Never trim a VMEM
#                  on it (ISSUES.md #8, docs/IRIS_CLUSTER_INFO.md).
#   STATE          first word only ("CANCELLED by <uid>" -> CANCELLED)
#   NODE
#
# CLASS and INPUT_BYTES are written to jobs.tsv by QRUN at submit time,
# so runs submitted before they existed show "-". The sacct columns
# show "-" once sacct has purged the job. Dry runs are skipped. The
# __08__STATUS job is left out: it is still running when it calls this.
#
# exit status: 0, or 1 when no run directory is found
#

usage () {
    echo
    echo "usage: runStats.sh [-o FILE] [RUNDIR ...]"
    echo
    echo "  with no RUNDIR, reports every run under ./SLURM.PEMAP"
    echo
    exit "$1"
}

REPORT=""
while getopts "o:h" opt; do
    case $opt in
        o)
            REPORT=$OPTARG
            ;;
        h)
            usage 0
            ;;
        \?)
            usage 1
            ;;
    esac
done

shift $((OPTIND - 1))

if [ "$#" -eq 0 ]; then
    set -- SLURM.PEMAP
fi

#
# Same argument rule as checkRun.sh: a run directory holds jobs.tsv,
# anything else is searched one level down for run directories.
#
RUNDIRS=()
for ARG in "$@"; do
    if [ -e "$ARG/jobs.tsv" ]; then
        RUNDIRS+=("$ARG")
    elif [ -d "$ARG" ]; then
        for RDIR in "$ARG"/*; do
            if [ -e "$RDIR/jobs.tsv" ]; then
                RUNDIRS+=("$RDIR")
            fi
        done
    else
        echo "runStats.sh: no such run directory [$ARG]" >&2
    fi
done

if [ "${#RUNDIRS[@]}" -eq 0 ]; then
    echo "runStats.sh: no run directories found" >&2
    exit 1
fi

statsOneRun () {

    RUNDIR=$1

    SAMPLE=""
    GENOME=""
    TAG=""
    DRYRUN=""
    if [ -e "$RUNDIR/RUNINFO" ]; then
        SAMPLE=$(sed -n 's/^SAMPLE=//p' "$RUNDIR/RUNINFO")
        GENOME=$(sed -n 's/^GENOME=//p' "$RUNDIR/RUNINFO")
        TAG=$(sed -n 's/^TAG=//p' "$RUNDIR/RUNINFO")
        DRYRUN=$(sed -n 's/^DRYRUN=//p' "$RUNDIR/RUNINFO")
    fi

    if [ "$DRYRUN" != "" ]; then
        return
    fi

    if [ "$GENOME" != "" ]; then
        GENOME=$(basename "$GENOME")
    fi

    IDS=$(awk -F'\t' '/^#/{next} NF>0 && $2 !~ /__08__STATUS$/ {print $1}' \
              "$RUNDIR/jobs.tsv" | tr '\n' ',' | sed 's/,$//')

    if [ "$IDS" == "" ]; then
        return
    fi

    #
    # No -X: MaxRSS is only reported on the .batch step row, the rest on
    # the allocation row.
    #
    # Slurm job ids get reused. Once sacct purges a run, `sacct -j` on
    # its ids returns whoever got those ids next (seen 2026-12-11: the
    # ids of a 2026-09-02 run came back as other users' November jobs).
    # -D returns every record for an id and the awk keeps only the one
    # whose JobName is the name in jobs.tsv.
    #
    SACCT=$(sacct -D -n -P -j "$IDS" \
                --format=JobID,JobName,Partition,TimelimitRaw,AllocCPUS,ReqMem,ElapsedRaw,MaxRSS,State,NodeList \
                2>/dev/null)

    #
    # Three passes: jobs.tsv for the expected names, sacct, then jobs.tsv
    # again for the output rows.
    #
    awk -F'\t' -v OFS='\t' \
        -v run="$(basename "$RUNDIR")" -v sample="${SAMPLE:--}" \
        -v genome="${GENOME:--}" -v tag="$TAG" '

        # sacct memory ("32184K", "5G", "1.50G", bare bytes "0") to whole
        # MB. Anything else, e.g. the old per-node/per-cpu "32Gn" or
        # "4000Mc", is "-" rather than a wrong number.
        function mb(x,   n, u) {
            if (x ~ /^[0-9]+$/) { return sprintf("%.0f", x / 1048576) }
            if (x !~ /^[0-9.]+[KMGT]$/) { return "-" }
            u = substr(x, length(x), 1)
            n = x + 0
            if (u == "K") { return sprintf("%.0f", n / 1024) }
            if (u == "M") { return sprintf("%.0f", n) }
            if (u == "G") { return sprintf("%.0f", n * 1024) }
            return sprintf("%.0f", n * 1024 * 1024)
        }

        function d(x) { return (x == "") ? "-" : x }

        FNR == 1 { pass++ }

        pass == 1 {
            if ($0 !~ /^#/ && NF > 0) { want[$1] = $2 }
            next
        }

        #
        # sacct lists each job record followed by its steps, so cur is
        # the id of the last record that matched, and a .batch row is
        # kept only when it follows its own matching record.
        #
        pass == 2 {
            split($0, f, "|")
            if (f[1] !~ /\./) {
                cur = ""
                if (f[1] ~ /^[0-9]+$/ && f[2] != "" && want[f[1]] == f[2]) {
                    id = f[1]
                    cur = id
                    part[id] = f[3]
                    tlim[id] = f[4]
                    ncpu[id] = f[5]
                    reqm[id] = mb(f[6])
                    secs[id] = f[7]
                    split(f[9], s, " ")
                    state[id] = s[1]
                    node[id] = f[10]
                }
            } else if (f[1] ~ /^[0-9]+\.batch$/) {
                split(f[1], b, ".")
                if (b[1] == cur) { rss[cur] = mb(f[8]) }
            }
            next
        }

        /^#/ { next }
        NF == 0 { next }
        $2 ~ /__08__STATUS$/ { next }

        {
            id = $1
            step = $2
            if (tag != "" && index(step, tag) == 1) {
                step = substr(step, length(tag) + 1)
            }
            sub(/^_+/, "", step)
            sub(/__[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/, "", step)

            print run, sample, genome, step, id, d($4), d($5), \
                  d(part[id]), d(tlim[id]), d(ncpu[id]), d(reqm[id]), \
                  d(secs[id]), d(rss[id]), d(state[id]), d(node[id])
        }

    ' "$RUNDIR/jobs.tsv" <(printf '%s\n' "$SACCT") "$RUNDIR/jobs.tsv"
}

TABLE=$(
    printf 'RUN\tSAMPLE\tGENOME\tSTEP\tJOBID\tCLASS\tINPUT_BYTES\tPARTITION'
    printf '\tTIMELIMIT_MIN\tNCPU\tREQMEM_MB\tELAPSED_SEC\tMAXRSS_MB\tSTATE\tNODE\n'
    for RUNDIR in "${RUNDIRS[@]}"; do
        statsOneRun "$RUNDIR"
    done
)

if [ "$REPORT" != "" ]; then
    printf '%s\n' "$TABLE" | tee "$REPORT"
else
    printf '%s\n' "$TABLE"
fi
