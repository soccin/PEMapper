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
    cat $MAPPING | awk -v S=$sample '$2==S{print $4}' \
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
