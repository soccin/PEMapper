#!/bin/bash
SDIR="$( cd "$( dirname "$0" )" && pwd )"

if [ ! -e $SDIR/bin/venv/bin/activate ]; then
    echo -e "\n   Need to install venv"
    echo -e "   Run \`mkVenv\` in bin folder\n"
    exit 1
fi

export PATH=$SDIR/bin:$PATH
source $SDIR/bin/slurm.sh

SCRIPT_VERSION=$(git --git-dir=$SDIR/.git --work-tree=$SDIR describe --always --long)
PIPENAME="PEMapper"

##
# Process command args

TAG=qPEMAP

COMMAND_LINE=$*
function usage {
    echo
    echo "usage: $PIPENAME/pipe.sh [-s SAMPLENAME] [-t TAG] [-b BWAFLAG] [-L] [-D|--skip-md] GENOME SAMPLEDIR"
    echo "version=$SCRIPT_VERSION"
    echo "    -g ListGenomes"
    echo "    -L run clip, bwa, sort, merge, stats and MarkDuplicates in the LONG"
    echo "       (3 day) class whatever the input size. Without it they are"
    echo "       LONG only above PEMAP_LONG_PAIR_GB per FASTQ pair or"
    echo "       PEMAP_LONG_SAMPLE_GB per sample (gzipped; default 6 and 40)"
    echo "    -D, --skip-md"
    echo "       skip MarkDuplicates. The merged <SAMPLE>.bam is the final BAM and"
    echo "       the output folder name ends in __NoMD"
    echo
    exit "$1"
}

#
# lib/genomes holds the config fragments as plain files, plus the IRIS/ and
# JUNO/ archive directories. A plain `ls` listed those two as though they
# were genomes. -L so a symlinked config still counts as a file.
#
function listGenomes {
    find -L $SDIR/lib/genomes -maxdepth 1 -type f -printf "%f\n" | sort
}

BWA_OPTS="-M"
SAMPLENAME="__NotDefined"
FORCE_LONG=no
SKIP_MD=no

#
# With one dash, getopts reads -skip-md as "-s kip-md": the sample would be
# named kip-md and MarkDuplicates would run.
#
for ARG in "$@"; do
    if [ "$ARG" == "-skip-md" ]; then
        echo "pipe.sh: unknown option -skip-md; use --skip-md or -D"
        usage 1
    fi
done

#
# getopts has no long options. "-:" makes it read --skip-md as option "-"
# with the argument "skip-md".
#
while getopts "s:hgb:t:LD-:" opt; do
    case $opt in
        s)
            SAMPLENAME=$OPTARG
            ;;
        t)  TAG=$OPTARG
	    ;;
        b)
            BWA_OPTS=$BWA_OPTS" -"$OPTARG
            ;;
        L)
            FORCE_LONG=yes
            ;;
        D)
            SKIP_MD=yes
            ;;
        -)
            case $OPTARG in
                skip-md)
                    SKIP_MD=yes
                    ;;
                *)
                    echo "pipe.sh: unknown option --$OPTARG"
                    usage 1
                    ;;
            esac
            ;;
        h)
            usage 0
            ;;
        g)
            echo Currently defined genomes
            echo
            listGenomes
            echo
            exit
            ;;
        \?)
            usage 1
            ;;
    esac
done

shift $((OPTIND - 1))
if [ "$#" -lt "2" ]; then
    usage 1
fi

BWA_OPTS=$(echo $BWA_OPTS | perl -pe "s/^\s+//")
echo BWA_OPTS="["$BWA_OPTS"]"

##
# Time class of the heavy steps. Most runs are small (tests, amplicon,
# WES) and finish well inside the 3h MEDIUM class, which also starts far
# sooner than a 3-day LONG request. A step goes LONG only when its input
# is over a threshold, or for every heavy step with -L. Sizes are gzipped
# FASTQ bytes, R1+R2:
#
#   per pair     MAP_01 clip, MAP_02 bwa, MAP_03 read-group sort
#   per sample   04 MERGE, 05 STATS.as, 05 STATS, 05 MD
#
# 06-08 stay SHORT, as before. How long clip takes on a large pair has
# not been measured, so it follows the pair class rather than staying
# capped at 2:55 under -L.
#
# Defaults are from sample HCC9_T (2026-09-02, WES, 15 GiB gzipped in 6
# pairs): bwa took about 19 min per GiB of pair at 8 threads and
# MarkDuplicates 38 min for the whole sample. 6 and 40 GiB leave about
# 1.5x headroom under the 2:55 MEDIUM walltime. Every run writes
# RUNSTATS.tsv (bin/runStats.sh) with each job's input size and elapsed
# time, so these can be retuned from real runs.
#
PEMAP_LONG_PAIR_GB=${PEMAP_LONG_PAIR_GB:-6}
PEMAP_LONG_SAMPLE_GB=${PEMAP_LONG_SAMPLE_GB:-40}

for THRESHOLD_VAR in PEMAP_LONG_PAIR_GB PEMAP_LONG_SAMPLE_GB; do
    case "${!THRESHOLD_VAR}" in
        ''|*[!0-9]*)
            echo -e "\n\n   FATAL ERROR: $THRESHOLD_VAR must be a whole number of GiB [${!THRESHOLD_VAR}]\n\n"
            exit 1
            ;;
    esac
done

#
# Force base 10: bash reads a leading zero as octal, so 08 would be an
# arithmetic error and 010 would mean 8.
#
PEMAP_LONG_PAIR_GB=$((10#$PEMAP_LONG_PAIR_GB))
PEMAP_LONG_SAMPLE_GB=$((10#$PEMAP_LONG_SAMPLE_GB))

LONG_PAIR_BYTES=$((PEMAP_LONG_PAIR_GB * 1024 * 1024 * 1024))
LONG_SAMPLE_BYTES=$((PEMAP_LONG_SAMPLE_GB * 1024 * 1024 * 1024))

GENOME=$1
shift

# -f not -e: -e matches the IRIS/ and JUNO/ archive directories, and
# sourcing a directory is a shell error, not a missing-genome message.
if [ -f $SDIR/lib/genomes/$GENOME ]; then
    source $SDIR/lib/genomes/$GENOME
else
    if [ -f $GENOME ]; then
        source $GENOME
    else
        echo
        echo GENOME=$GENOME Not Defined
        echo "Currently available (builtin) genomes"
        listGenomes
        echo
        exit
    fi
fi

#
# Genome tag for the output tree. $GENOME can be a bare name under
# lib/genomes or a path to a one-off config, so take the basename.
#
GENOME_NAME=$(basename $GENOME)

SAMPLEDIRS=$*
SAMPLEDIRS=$(echo $SAMPLEDIRS | tr ';' ' ')

#
# Absolutize the sample directories. BASE1 is the full FASTQ path with
# '/' replaced by '_', so a relative path leaves every intermediate in
# $SCRATCH named '.._...' -- a dotfile that plain ls hides. It also makes
# `basename` give a real sample name when the dir is passed as '.'.
# (cd; pwd) keeps symlinks in the path, unlike readlink -f.
#
SAMPLEDIRS_ABS=""
for SAMPLEDIR_I in $SAMPLEDIRS; do
    SAMPLEDIR_ABS=$(cd "$SAMPLEDIR_I" 2>/dev/null && pwd)
    if [ "$SAMPLEDIR_ABS" == "" ]; then
        echo -e "\n\n   FATAL ERROR: no such sample directory [$SAMPLEDIR_I]\n\n"
        exit 1
    fi
    SAMPLEDIRS_ABS="$SAMPLEDIRS_ABS $SAMPLEDIR_ABS"
done
SAMPLEDIRS=$(echo $SAMPLEDIRS_ABS)

# Only used to derive the default SAMPLENAME
SAMPLEDIR=$(echo $SAMPLEDIRS | awk '{print $1}')

if [ $SAMPLENAME == "__NotDefined" ]; then
    SAMPLENAME=$(basename $SAMPLEDIR)
    if [ "$SAMPLENAME" == "" ]; then
        echo "Error in sample name processing; Null sample name"
        exit
    fi
fi

echo SAMPLENAME=$SAMPLENAME
TAG=${TAG}_$$_$SAMPLENAME

#
# SCRATCH holds the inter-job intermediates so it has to be on a shared
# filesystem; /scratch is WekaFS and visible from every compute node.
# The DTS level groups a batch run and the uuid keeps concurrent pipe.sh
# runs from colliding, since runPEMapperMultiDirectories.sh can start
# several of them within the same second.
#
DTS=$(date +%Y%m%d_%H%M%S)
PEMAP_SCRATCH_ROOT=${PEMAP_SCRATCH_ROOT:-/scratch/core001/bic/${USER:-$(id -un)}/PEMapper}
export SCRATCH=$PEMAP_SCRATCH_ROOT/${DTS}/$(uuidgen -t)
mkdir -p $SCRATCH
if [ ! -d "$SCRATCH" ]; then
    echo -e "\n\n   FATAL ERROR: can not create SCRATCH [$SCRATCH]"
    echo -e "   Set PEMAP_SCRATCH_ROOT to a shared filesystem you can write\n\n"
    exit 1
fi
echo SCRATCH=$SCRATCH
echo SCRATCH=$SCRATCH >> $SCRATCH/RUNLOG
echo SAMPLENAME=$SAMPLENAME >> $SCRATCH/RUNLOG
echo BWA_OPTS=$BWA_OPTS >> $SCRATCH/RUNLOG
echo GENOME=$GENOME >> $SCRATCH/RUNLOG
echo TAG=$TAG >> $SCRATCH/RUNLOG

##
# Everything needed to check the run afterwards lives in one directory:
# every job's log, the resolved sbatch line, the job-id manifest QRUN
# appends to, and RUNINFO. bin/checkRun.sh reads it. Absolute, so the
# log paths it records are usable from anywhere.
#
export PEMAP_RUNDIR=$(pwd)/SLURM.PEMAP/${DTS}_$$_${SAMPLENAME}
mkdir -p $PEMAP_RUNDIR
echo PEMAP_RUNDIR=$PEMAP_RUNDIR
echo PEMAP_RUNDIR=$PEMAP_RUNDIR >> $SCRATCH/RUNLOG

{
    echo DATE=$(date)
    echo HOST=$(hostname)
    echo USER=$USER
    echo SAMPLE=$SAMPLENAME
    echo TAG=$TAG
    echo GENOME=$GENOME
    echo BWA_OPTS=$BWA_OPTS
    echo VERSION=$SCRIPT_VERSION
    echo SCRATCH=$SCRATCH
    echo CWD=$(pwd)
    echo CMD=$0 $COMMAND_LINE
} > $PEMAP_RUNDIR/RUNINFO

if [ "$PEMAP_DRYRUN" != "" ]; then
    echo DRYRUN=yes >> $PEMAP_RUNDIR/RUNINFO
fi


##
# HiSeq TrueSeq maximal common adapter

ADAPTER="AGATCGGAAGAGC"
BWA_VERSION=$(bwa 2>&1 | fgrep Version | awk '{print $2}')

# bin/bwa is a symlink pinning the version in the repo; PATH puts
# $SDIR/bin first. Bash skips a broken symlink during lookup, so a
# dangling link falls through to whatever bwa a user happens to have.
if [ "$BWA_VERSION" == "" ]; then
    echo -e "\n\n   FATAL ERROR: no usable bwa on PATH [$(command -v bwa)]\n\n"
    exit 1
fi

echo BWA_VERSION=$BWA_VERSION
echo BWA_VERSION=$BWA_VERSION >> $SCRATCH/RUNLOG

JOBS=""
BAMFILES=""
MAP_IDS=""
SAMPLE_BYTES=0

# Remember whether MINLENGTH came in from the environment; it gets
# exported below and would otherwise look set from the second pair on.
MINLENGTH_ENV=$MINLENGTH

#
# The second -name catches <name>.R1.fastq.gz, which the first misses
# because it needs at least one character between R1. and .fastq.gz.
#
FASTQFILES=$(find -L $SAMPLEDIRS \( -name "*[_.]R1[_.]*.fastq.gz" -o -name "*.R1.fastq.gz" \))
echo "FASTQFILES="$FASTQFILES

if [ "$FASTQFILES" == "" ]; then
    echo "Can not find any FASTQFILES"
    exit
fi


for FASTQ1 in $FASTQFILES; do

	#
	# Match on the file name only: a dot-named file inside a bcl2fastq
	# Sample_R1_... folder would otherwise take the _R1_ branch and abort.
	#
	case "${FASTQ1##*/}" in
		*_R1_*)
        #
        # The old coded failed if the sample name had `R1_` in it.
        # This version makes sure we only replace the _R1_ at the
        # end of the filename, and not any R1 in the sample name
        # part.
        # For example, if the fastq filename was:
        #
        #   .../Sample_R1_FP_IGO_16991_1/R1_FP_IGO_16991_1_S1_L001_R1_001.fastq.gz
        #
        # note the R1 in the sample name in the standard Illumina bcl2fastq output
        # would be replaced: Sample_R1_FP_IGO_16991_1 => Sample_R2_FP_IGO_16991_1
        # which is incorrect.
        #
        R1TAG=$(echo $FASTQ1 | perl -ne 'm/(_R1_\d+\.fastq\.gz)$/; print $1')
        R2TAG=${R1TAG/_R1_/_R2_}
		;;

		*.R1.*)
        #
        # Dot separated names, same rule: anchor on the LAST .R1. before
        # the .fastq.gz suffix so an R1 in the sample name is not touched.
        # The leading .* forces the rightmost match. Both .R1.fastq.gz
        # and .R1.<anything>.fastq.gz are accepted.
        #
        R1TAG=$(echo $FASTQ1 | perl -ne 'm/.*(\.R1(?:\.[^\/]*?)?\.fastq\.gz)$/; print $1')
        R2TAG=${R1TAG/.R1./.R2.}
		;;

		*)
		echo
		echo "FATAL ERROR; INVALID FASTQ1 filename =" $FASTQ1
		exit 1

	esac

    # An empty tag means the name matched the find pattern but not the
    # rename anchor; without this the strip below is a no-op and FASTQ2
    # would silently come back equal to FASTQ1.
    if [ "$R1TAG" == "" ]; then
        echo -e "\n\n   FATAL ERROR; can not locate R1 tag in $FASTQ1\n\n"
        exit 1
    fi

    FASTQ2=${FASTQ1%$R1TAG}$R2TAG
    if [ ! -e "$FASTQ2" ]; then
        echo -e "\n\n   FATAL ERROR in R1=>R2 rename [$FASTQ1 => $FASTQ2]\n\n"
        exit 1
    fi

    BASE1=$(echo $FASTQ1 | tr '/' '_')
    BASE2=$(echo $FASTQ2 | tr '/' '_')
    UUID=$(uuidgen)

    # -L: the FASTQ are often symlinks into the delivery area.
    PAIR_BYTES=$(( $(stat -L -c %s $FASTQ1) + $(stat -L -c %s $FASTQ2) ))
    SAMPLE_BYTES=$((SAMPLE_BYTES + PAIR_BYTES))

    PAIR_CLASS=MEDIUM
    if [ "$FORCE_LONG" == "yes" ] || [ $PAIR_BYTES -gt $LONG_PAIR_BYTES ]; then
        PAIR_CLASS=LONG
    fi
    echo PAIR_BYTES=$PAIR_BYTES PAIR_CLASS=$PAIR_CLASS
    echo PAIR_BYTES=$PAIR_BYTES PAIR_CLASS=$PAIR_CLASS $FASTQ1 >> $SCRATCH/RUNLOG

    # Recorded by QRUN in jobs.tsv for bin/runStats.sh.
    PEMAP_JOB_BYTES=$PAIR_BYTES

    # if MINLENGTH not set in ENV then set to 1/2 read length
    if [ "$MINLENGTH_ENV" == "" ]; then

        # Get readlength
        ONE_HALF_READLENGTH=$(zcat $FASTQ1 | $SDIR/bin/getReadLength.py | awk '{printf("%d\n",$1/2)}')
        echo ONE_HALF_READLENGTH=$ONE_HALF_READLENGTH
        echo ONE_HALF_READLENGTH=$ONE_HALF_READLENGTH >> $SCRATCH/RUNLOG

        if [ "$ONE_HALF_READLENGTH" == "" ] || [ "$ONE_HALF_READLENGTH" == "0" ]; then
            echo -e "\n\n   FATAL ERROR: read length detection failed [$FASTQ1]\n\n"
            exit 1
        fi

        export MINLENGTH=$ONE_HALF_READLENGTH

    fi

    QRUN 2 ${TAG}_MAP_01__$UUID VMEM 5 $PAIR_CLASS \
        clipAdapters.sh $ADAPTER $FASTQ1 $FASTQ2
    CLIP_ID=$JOBID

    CLIPSEQ1=$SCRATCH/${BASE1}___CLIP.fastq
    CLIPSEQ2=$SCRATCH/${BASE2}___CLIP.fastq

    BWA_THREADS=8

    echo -e "@PG\tID:$PIPENAME\tVN:$SCRIPT_VERSION\tCL:$0 ${COMMAND_LINE}" >> $SCRATCH/${BASE1%%.fastq*}.sam

    QRUN $BWA_THREADS ${TAG}_MAP_02__$UUID HOLD $CLIP_ID VMEM 32 $PAIR_CLASS \
        bwa mem $BWA_OPTS -t $BWA_THREADS $GENOME_BWA $CLIPSEQ1 $CLIPSEQ2 \>\>$SCRATCH/${BASE1%%.fastq*}.sam
    BWA_ID=$JOBID

    # VMEM 32 not 26: the picard wrappers derive their heap from this
    # number (bin/picardJvm.sh), leaving a fixed 9g for JVM overhead and
    # page cache. --mem is a hard cgroup cap here, so a tighter request
    # would OOM rather than just run slower. 32 gives -Xmx23g.
    QRUN 2 ${TAG}_MAP_03__$UUID HOLD $BWA_ID VMEM 32 $PAIR_CLASS \
        picard.local AddOrReplaceReadGroups MAX_RECORDS_IN_RAM=5000000 CREATE_INDEX=true SO=coordinate \
        LB=$SAMPLENAME PU=${BASE1%$R1TAG} SM=$SAMPLENAME PL=illumina CN=GCL \
        I=$SCRATCH/${BASE1%%.fastq*}.sam O=$SCRATCH/${BASE1%%.fastq*}.bam
    MAP_IDS="$MAP_IDS $JOBID"

    BAMFILES="$BAMFILES $SCRATCH/${BASE1%%.fastq*}.bam"

done

echo
echo BAMFILES=$BAMFILES
echo MAP_IDS=$MAP_IDS
echo BAMFILES=$BAMFILES >> $SCRATCH/RUNLOG
echo MAP_IDS=$MAP_IDS >> $SCRATCH/RUNLOG
echo

INPUTS=$(echo $BAMFILES | tr ' ' '\n' | awk '{print "I="$1}')

BWATAG=$(echo $BWA_OPTS | perl -pe 's/-//g' | tr ' ' '_')

#
# Create output folder
#
OUTDIR=out___$BWATAG

if [ "$NO_CLIP" == "Yes" ]; then

    OUTDIR=${OUTDIR}__NoClip

fi

if [ "$SKIP_MD" == "yes" ]; then

    OUTDIR=${OUTDIR}__NoMD

fi

OUTDIR=$OUTDIR/$GENOME_NAME/$SAMPLENAME
mkdir -p $OUTDIR
echo OUTDIR=$OUTDIR >> $PEMAP_RUNDIR/RUNINFO

SAMPLE_CLASS=MEDIUM
if [ "$FORCE_LONG" == "yes" ] || [ $SAMPLE_BYTES -gt $LONG_SAMPLE_BYTES ]; then
    SAMPLE_CLASS=LONG
fi
echo SAMPLE_BYTES=$SAMPLE_BYTES SAMPLE_CLASS=$SAMPLE_CLASS

{
    echo FORCE_LONG=$FORCE_LONG
    echo SKIP_MD=$SKIP_MD
    echo PEMAP_LONG_PAIR_GB=$PEMAP_LONG_PAIR_GB
    echo PEMAP_LONG_SAMPLE_GB=$PEMAP_LONG_SAMPLE_GB
    echo SAMPLE_BYTES=$SAMPLE_BYTES
    echo SAMPLE_CLASS=$SAMPLE_CLASS
} | tee -a $SCRATCH/RUNLOG >> $PEMAP_RUNDIR/RUNINFO

PEMAP_JOB_BYTES=$SAMPLE_BYTES

QRUN 2 ${TAG}__04__MERGE HOLD "$MAP_IDS" VMEM 32 $SAMPLE_CLASS \
    picard.local MergeSamFiles SO=coordinate CREATE_INDEX=true \
    O=$OUTDIR/${SAMPLENAME}.bam $INPUTS
MERGE_ID=$JOBID

QRUN 2 ${TAG}__05__STATS.as HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
    picard.local CollectAlignmentSummaryMetrics \
    I=$OUTDIR/${SAMPLENAME}.bam O=$OUTDIR/${SAMPLENAME}___AS.txt \
    R=$GENOME_FASTA \
    LEVEL=null LEVEL=SAMPLE
ASTAT_ID=$JOBID

QRUN 2 ${TAG}__05__STATS HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
    picardV2 CollectInsertSizeMetrics \
    I=$OUTDIR/${SAMPLENAME}.bam O=$OUTDIR/${SAMPLENAME}___INS.txt \
	H=$OUTDIR/${SAMPLENAME}___INSHist.pdf \
    R=$GENOME_FASTA
INS_ID=$JOBID

# QRUN 2 ${TAG}__05__STATS.gcb HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
#     picard.local CollectGcBiasMetrics \
#     I=$OUTDIR/${SAMPLENAME}.bam O=$OUTDIR/${SAMPLENAME}___GCB.txt \
#     CHART=$OUTDIR/${SAMPLENAME}___GCB.pdf \
#     S=$OUTDIR/${SAMPLENAME}___GCBsummary.txt \
#     R=$GENOME_FASTA

# QRUN 2 ${TAG}__05__STATS.wgs HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
#     picard.local CollectWgsMetrics \
#     I=$OUTDIR/${SAMPLENAME}.bam O=$OUTDIR/${SAMPLENAME}___WGS.txt \
#     R=$GENOME_FASTA

#
# With -D|--skip-md there is no MarkDuplicates and the merged BAM is the
# final BAM. __07b_CLEANUP below deletes the merged BAM, so it must be
# skipped too; keep the two conditions the same.
#
if [ "$SKIP_MD" == "no" ]; then

    QRUN 2 ${TAG}__05__MD HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
        picardV2 MarkDuplicates USE_JDK_INFLATER=TRUE USE_JDK_DEFLATER=TRUE \
        I=$OUTDIR/${SAMPLENAME}.bam \
        O=$OUTDIR/${SAMPLENAME}___MD.bam \
        M=$OUTDIR/${SAMPLENAME}___MD.txt \
        CREATE_INDEX=true \
        R=$GENOME_FASTA
    MD_ID=$JOBID

fi

# if [ "$DBSNP" != "" ]; then
#     QRUN 2 ${TAG}__05__STATS.oxog HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
#         picardV2  CollectOxoGMetrics \
#         R=$GENOME_FASTA \
#         DB_SNP=$DBSNP \
#         I=$OUTDIR/${SAMPLENAME}.bam \
#         O=$OUTDIR/${SAMPLENAME}___OxoG.txt
# else
#     QRUN 2 ${TAG}__05__STATS.oxog HOLD $MERGE_ID VMEM 32 $SAMPLE_CLASS \
#         picardV2  CollectOxoGMetrics \
#         R=$GENOME_FASTA \
#         I=$OUTDIR/${SAMPLENAME}.bam \
#         O=$OUTDIR/${SAMPLENAME}___OxoG.txt
# fi

#
# POST only consumes ___AS.txt so it holds on the AlignmentSummary job
# alone; the LSF glob "${TAG}__05__STATS*" also caught the InsertSize
# job, which it never needed.
#
QRUN 1 ${TAG}__06__POST HOLD $ASTAT_ID SHORT \
	transposeASMetrics.sh $OUTDIR/${SAMPLENAME}___AS.txt \>$OUTDIR/${SAMPLENAME}___ASt.txt

#
# Disabled for the IRIS port: SCRATCH now lives outside the working
# directory, so keep it around until the port is validated.
#
# QRUN 1 ${TAG}__07a_CLEANUP HOLD $MERGE_ID SHORT \
#      rm -rf $SCRATCH

# Not with -D|--skip-md: the merged BAM is then the only BAM.
if [ "$SKIP_MD" == "no" ]; then

    QRUN 1 ${TAG}__07b_CLEANUP HOLD $MD_ID SHORT \
         rm -rf $OUTDIR/${SAMPLENAME}.bam $OUTDIR/${SAMPLENAME}.bai

fi

##
# The verdict on the whole run. HOLDANY is afterany, so this job runs
# whatever happened upstream; an afterok hold would be cancelled by
# exactly the failures it exists to report. Its first line is
# "PEMAP STATUS: OK" or "PEMAP STATUS: FAILED" followed by which jobs
# failed and where their logs are.
#
# runStats.sh goes first and checkRun.sh last, so the job's exit status
# is still the verdict. RUNSTATS.tsv is each job's input size and
# elapsed time, kept with the outputs because sacct purges.
#
QRUN 1 ${TAG}__08__STATUS HOLDANY "$PEMAP_ALL_IDS" SHORT \
    runStats.sh -o $OUTDIR/RUNSTATS.tsv $PEMAP_RUNDIR \; \
    checkRun.sh -o $OUTDIR/RUNSTATUS.txt $PEMAP_RUNDIR

#
# Written last on purpose: checkRun.sh reads a manifest without it as a
# run whose submission was cut short. A failed sbatch exits QRUN, which
# leaves the jobs already submitted running and the rest of the graph
# never queued -- those jobs can all succeed, so without this marker a
# truncated run would report OK.
#
echo SUBMIT_COMPLETE=yes >> $PEMAP_RUNDIR/RUNINFO

echo
echo "Status will be written to $OUTDIR/RUNSTATUS.txt when the run ends"
echo "Check at any time with: $SDIR/bin/checkRun.sh $PEMAP_RUNDIR"
echo

