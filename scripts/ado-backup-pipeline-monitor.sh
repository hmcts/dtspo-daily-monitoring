#!/usr/bin/env bash

# This opt-in PoC checks an Azure DevOps pipeline for its latest completed and successful runs.
# If older than the supplied dates (amber and red) it will save the relevant message to the
# slackThread variable and save the final output to file

### Setup script environment
set -e

# Source central functions script
source scripts/common-functions.sh

adoToken=
adoProject=
adoPipelineName=
adoPipelineDefinitionId=
adoPipelineBranch=
adoOrganization=hmcts
alertOnFailure=false
adoTimeForAmber=3
adoTimeForRed=5
weekdayOnly=false

usage(){
>&2 cat << EOF
    ------------------------------------------------
    Script to check Azure DevOps pipeline runs
    ------------------------------------------------
    Usage: $0
        [ -t | --adoToken ]
        [ -p | --adoProject ]
        [ -n | --adoPipelineName ]
        [ -i | --adoPipelineDefinitionId ]
        [ -b | --adoPipelineBranch ]
        [ --adoOrganization ]
        [ --alertOnFailure ]
        [ -a | --adoTimeForAmber ]
        [ -r | --adoTimeForRed ]
        [ -w | --weekdayOnly ]
        [ -h | --help ]
EOF
exit 1
}

args=$(getopt -a -o t:p:n:i:b:a:r:w:h: --long adoToken:,adoProject:,adoPipelineName:,adoPipelineDefinitionId:,adoPipelineBranch:,adoOrganization:,alertOnFailure:,adoTimeForAmber:,adoTimeForRed:,weekdayOnly:,help -- "$@")
if [[ $? -gt 0 ]]; then
    usage
fi

eval set -- ${args}
while :
do
    case $1 in
        -h | --help)                    usage                       ; shift   ;;
        -t | --adoToken)                adoToken=$2                 ; shift 2 ;;
        -p | --adoProject)              adoProject=$2               ; shift 2 ;;
        -m | --adoPipelineName)         adoPipelineName=$2          ; shift 2 ;;
        -i | --adoPipelineDefinitionId) adoPipelineDefinitionId=$2  ; shift 2 ;;
        -b | --adoPipelineBranch)       adoPipelineBranch=$2        ; shift 2 ;;
        --adoOrganization)              adoOrganization=$2          ; shift 2 ;;
        --alertOnFailure)               alertOnFailure=$2           ; shift 2 ;;
        -a | --adoTimeForAmber)         adoTimeForAmber=$2          ; shift 2 ;;
        -r | --adoTimeForRed)           adoTimeForRed=$2            ; shift 2 ;;
        -w | --weekdayOnly)             weekdayOnly=$2              ; shift 2 ;;
        # -- means the end of the arguments; drop this, and break out of the while loop
        --) shift; break ;;
        *) >&2 echo Unsupported option: $1
            usage ;;
    esac
done

if [[ -z "$adoToken" || -z "$adoProject" || -z "$adoPipelineName" || -z "$adoPipelineDefinitionId" || -z "$adoPipelineBranch" ]]; then
    {
        echo "---------------------------------"
        echo 'Please supply all of:'
        echo '- Azure DevOps Token '
        echo '- Azure DevOps Project name '
        echo '- Azure DevOps Pipeline Name'
        echo '- Azure DevOps Pipeline Definition Id'
        echo '- Azure DevOps Pipeline Branch'
        echo "---------------------------------"
    } >&2
    exit 1
fi

calculate_business_date() {
    local days_to_go_back=$1
    local current_date=$($date_command +%Y-%m-%d)
    local business_days_found=0

    while [ $business_days_found -lt $days_to_go_back ]; do
        current_date=$($date_command -d "$current_date - 1 day" +%Y-%m-%d)
        # Check if it's not a weekend (1-5 are weekdays)
        day_of_week=$($date_command -d "$current_date" +%u)
        if [ $day_of_week -lt 6 ]; then
            ((business_days_found++))
        fi
    done
    echo $current_date
}

# Setup variables
slackThread=""
pipelineName=$(echo $adoPipelineName | sed 's/_/ /g' | sed 's/"//g')
branchName=$(echo $adoPipelineBranch | sed 's/"//g')

if [[ "$(echo "$weekdayOnly" | tr '[:upper:]' '[:lower:]')" == "true" ]]; then

    echo "Calculating amber and red thresholds with business days only..."

    # Get the dates considering only business days
    amber_date=$(calculate_business_date ${adoTimeForAmber})
    red_date=$(calculate_business_date ${adoTimeForRed})

    isoTimeAmber=$($date_command -d "$amber_date" +"%Y-%m-%dT%H:%M:%SZ")
    isoTimeRed=$($date_command -d "$red_date" +"%Y-%m-%dT%H:%M:%SZ")

    echo "Debug: Today is $($date_command +%A)"
    echo "Debug: Amber check date is $amber_date (${adoTimeForAmber} business days back)"
    echo "Debug: Red check date is $red_date (${adoTimeForRed} business days back)"
else
    isoTimeAmber=$($date_command -d "-${adoTimeForAmber} days" +"%Y-%m-%dT%H:%M:%SZ")
    isoTimeRed=$($date_command -d "-${adoTimeForRed} days" +"%Y-%m-%dT%H:%M:%SZ")
fi

echo "Amber Time since: $isoTimeAmber"
echo "Red Time since: $isoTimeRed"

slackLinkFormat="<https://dev.azure.com/$adoOrganization/$adoProject/_build?definitionId=$adoPipelineDefinitionId|$pipelineName pipeline>"
buildsUrl="https://dev.azure.com/$adoOrganization/$adoProject/_apis/build/builds"

get_builds() {
    curl --fail --silent --show-error --get -u ":$adoToken" "$buildsUrl" \
        --data-urlencode "api-version=7.0" \
        --data-urlencode "definitions=$adoPipelineDefinitionId" \
        --data-urlencode "branchName=$branchName" \
        --data-urlencode '$top=1' "$@"
}

report_check_error() {
    printf ':red_circle: %s could not be checked; review Azure DevOps access and pipeline logs.\n' "$slackLinkFormat" >> ado-pipeline-status.txt
    echo "Azure DevOps pipeline check failed for $adoOrganization/$adoProject/$adoPipelineDefinitionId" >&2
    exit 1
}

amberResponse=$(get_builds --data-urlencode 'resultFilter=succeeded' --data-urlencode "minTime=$isoTimeAmber") || report_check_error
amberCheck=$(jq -er '.count | select(type == "number" and (. == 0 or . == 1))' <<< "$amberResponse") || report_check_error
redResponse=$(get_builds --data-urlencode 'resultFilter=succeeded' --data-urlencode "minTime=$isoTimeRed") || report_check_error
redCheck=$(jq -er '.count | select(type == "number" and (. == 0 or . == 1))' <<< "$redResponse") || report_check_error

if [ "$redCheck" != 1 ]; then
    slackThread+=":red_circle: $slackLinkFormat hasn't run successfully in ${adoTimeForRed} days!"
elif [ "$amberCheck" != 1 ]; then
    slackThread+=":yellow_circle: $slackLinkFormat hasn't run successfully in ${adoTimeForAmber} days!"
else
    slackThread+=":green_circle: $slackLinkFormat ran successfully in the last ${adoTimeForAmber} days"
fi

if [[ "$alertOnFailure" == "true" ]]; then
    latestResponse=$(get_builds --data-urlencode 'statusFilter=completed' --data-urlencode 'queryOrder=finishTimeDescending') || report_check_error
    latestResult=$(jq -er '
        if .count == 0 and (.value | type == "array" and length == 0) then "no-completed-run"
        elif .count == 1 and (.value | type == "array" and length == 1)
            and .value[0].status == "completed"
            and (.value[0].result == "succeeded" or .value[0].result == "partiallySucceeded"
                or .value[0].result == "failed" or .value[0].result == "canceled")
        then .value[0].result else error("Invalid completed build response") end
    ' <<< "$latestResponse") || report_check_error
    if [[ "$latestResult" == "failed" || "$latestResult" == "canceled" ]]; then
        slackThread=":red_circle: $slackLinkFormat latest completed run was $latestResult. $slackThread"
    fi
fi

printf '%s\n' "$slackThread" >> ado-pipeline-status.txt
