#!/bin/bash
SDIR="$( cd "$( dirname "$0" )" && pwd )"

if [ ! -e $SDIR/bin/venv/bin/activate ]; then
    echo -e "\n   Need to install venv"
    echo -e "   Run \`mkVenv\` in bin folder\n"
    exit 1
fi


function usage {
    echo "usage runPEMapperMultiDirectories.sh [-t TAG] [-L] [-D|--skip-md] GENOME MAPPING_FILE"
    exit "$1"
}

TAG=qPEMAP
LONG_OPT=""
MD_OPT=""

# "-:" is how getopts reads --skip-md; see pipe.sh.
while getopts "t:LD-:" opt; do
    case $opt in
        t)  TAG=$OPTARG
            ;;
        L)  LONG_OPT="-L"
            ;;
        D)  MD_OPT="-D"
            ;;
        -)
            case $OPTARG in
                skip-md)
                    MD_OPT="-D"
                    ;;
                *)
                    echo "runPEMapperMultiDirectories.sh: unknown option --$OPTARG"
                    usage 1
                    ;;
            esac
            ;;
        \?)
            usage 1
            ;;
    esac
done

shift $((OPTIND - 1))

if [ "$#" -ne 2 ]; then
    usage 1
fi

GENOME=$1
MAPPING=$2

for sample in $(cat $MAPPING | cut -f2 | sort | uniq); do

    NUMJOBS=$(squeue -h -u $USER | wc -l);
    while [ $NUMJOBS -gt 2000 ]; do
        date
        echo NUMJOBS=$NUMJOBS;
        NUMJOBS=$(squeue -h -u $USER | wc -l);
        sleep 60;
    done

    echo "========================================"
    echo $sample;

    #
    # Split on tabs, as the cut above does, so a space inside a column does
    # not shift the ones after it. The " *" drops spaces next to a tab.
    #
    SAMPLEDIRS=$(awk -F' *\t *' -v S=$sample '$2==S{print $4}' $MAPPING)

    # Without a folder xargs would still run pipe.sh, which only prints usage.
    if [ "$SAMPLEDIRS" == "" ]; then
        echo "ERROR: no FASTQ folder for sample [$sample] in $MAPPING; nothing submitted for it"
        echo "========================================"
        continue
    fi

    echo "$SAMPLEDIRS" \
        | xargs $SDIR/pipe.sh -t $TAG $LONG_OPT $MD_OPT -s $sample $GENOME
    echo "done with $sample"
    echo "========================================"

done

echo
echo
echo DONE
echo
echo "Check every sample in this batch with:"
echo "    $SDIR/bin/checkRun.sh"
echo
echo "Each sample also writes its own out___*/<genome>/<sample>/RUNSTATUS.txt"
echo
