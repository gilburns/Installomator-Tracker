#!/bin/zsh
#
# Runs process_label.sh against every label in Labels/, and for each one
# appends a new entry to TrackedLabelDetails/<label>.json if the resolved
# appNewVersion isn't already recorded there. Safe to run repeatedly - already
#-seen versions are left alone.
#
# Labels that fail to resolve (no appNewVersion/downloadURL, or a hard
# timeout) are recorded in failed_labels.json and skipped on subsequent full
# runs, since most such failures are structural (the label script itself
# never sets appNewVersion) and will fail identically every run until the
# label is fixed upstream. That cache is invalidated - and everything
# retried - whenever the content of Labels/ changes (a content hash, not the
# upstream repo's commit SHA, so unrelated upstream commits don't trigger a
# reset), or after 4 hours regardless, as a safety valve against a label
# that's stuck blacklisted from a one-off transient failure.
#
# Usage:
#   ./update_tracked_labels.sh                 # process every label
#   ./update_tracked_labels.sh --label firefoxpkg   # process a single label,
#                                                     # bypassing the failed-label skip
#   ./update_tracked_labels.sh --verbose        # log per-label progress to stderr
#   ./update_tracked_labels.sh --dry-run        # report what would change, write nothing

set -u

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
export LANG="en_US.UTF-8"

SCRIPT_DIR="${0:A:h}"
LABELS_DIR="$SCRIPT_DIR/Labels"
TRACKED_DIR="$SCRIPT_DIR/TrackedLabelDetails"
PROCESS_LABEL="$SCRIPT_DIR/process_label.sh"
FAILED_LABELS_FILE="$SCRIPT_DIR/failed_labels.json"
STATUS_CSV_FILE="$SCRIPT_DIR/label_status.csv"
STATUS_JSON_FILE="$SCRIPT_DIR/label_status.json"
TIMEOUT_SECS=60
FORCE_RETRY_INTERVAL_SECS=$((1 * 4 * 60 * 60))

# The fields kept in each TrackedLabelDetails/<label>.json entry. Everything
# else process_label.sh outputs (appCustomVersion, CLIArguments, ...) only
# goes into label_status.json.
TRACKED_KEYS='["appName", "appNewVersion", "blockingProcesses", "downloadURL", "downloadURLi386", "expectedTeamID", "label", "name", "timeStamp", "type"]'

verbose=0
dry_run=0
only_label=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --verbose) verbose=1; shift ;;
        --dry-run) dry_run=1; shift ;;
        --label) only_label="${2:-}"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--label <name>] [--verbose] [--dry-run]"
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

log() { [[ $verbose -eq 1 ]] && echo "$@" >&2; return 0 }

if ! command -v jq >/dev/null 2>&1; then
    echo "jq is required but not found in PATH" >&2
    exit 1
fi

if [[ ! -d "$LABELS_DIR" ]]; then
    echo "Labels directory not found: $LABELS_DIR" >&2
    exit 1
fi

mkdir -p "$TRACKED_DIR"

# Full process_label.sh output for every label resolved this run, one JSON
# object per line, for generateStatusFiles.
RUN_DETAILS_FILE=$(mktemp)
trap 'rm -f "$RUN_DETAILS_FILE"' EXIT

typeset -a labelFiles
if [[ -n "$only_label" ]]; then
    labelFiles=("$LABELS_DIR/$only_label.sh")
    if [[ ! -f "${labelFiles[1]}" ]]; then
        echo "Label file not found: ${labelFiles[1]}" >&2
        exit 1
    fi
else
    labelFiles=("$LABELS_DIR"/*.sh(N))
fi

if [[ ${#labelFiles[@]} -eq 0 ]]; then
    echo "No label files found in $LABELS_DIR" >&2
    exit 1
fi

# Runs process_label.sh for a single label with a hard timeout, since a hung
# network call in a label script would otherwise block the whole batch (and
# a scheduled CI run) indefinitely. Pass "x86_64" as the third argument to
# resolve the label under Rosetta instead of natively (see isDualArchLabel
# below).
#
# Implemented with perl's alarm()+exec instead of a shell background job +
# watchdog process: the background+`wait`+`kill` approach depends on zsh job
# control, which behaves inconsistently across invocation contexts (e.g. it
# reliably hangs for the full timeout when this script itself is invoked
# from inside a subshell/command-substitution, such as a calling loop doing
# out=$(./update_tracked_labels.sh ...)). alarm()+exec runs the target
# command in the foreground with no job-control dependency at all.
runLabelWithTimeout() {
    local labelFile="$1"
    local outFile="$2"
    local archFlag="${3:-}"

    if [[ -n "$archFlag" ]]; then
        perl -e 'alarm shift; exec @ARGV' "$TIMEOUT_SECS" /usr/bin/arch "-$archFlag" "$PROCESS_LABEL" "$labelFile" < /dev/null > "$outFile" 2>/dev/null
    else
        perl -e 'alarm shift; exec @ARGV' "$TIMEOUT_SECS" "$PROCESS_LABEL" "$labelFile" < /dev/null > "$outFile" 2>/dev/null
    fi

    return $?
}

# True if $1 looks like a usable absolute download URL: http(s) scheme and a
# real host (a dotted hostname or an IPv4 address). Catches labels that
# "succeed" with a broken URL, like a bare path scraped from a relative href
# ("/determinate-pkg/tag/v3.24.3/Universal") or a filename that landed where
# the host should be ("http://IriunWebcam-2.9.1.pkg/"). That second one is a
# syntactically valid hostname, so a host whose last label is an installer
# file extension is rejected too.
#
# A URL that is only a host ("https://github.com" or "https://github.com/")
# is rejected as well. downloadURLFromGit builds one when its asset lookup
# comes back empty ("https://github.com$(...)"), and no host root is ever a
# download. A host followed directly by a query string
# ("https://download.deon.de?action=2&...") is still accepted.
isValidDownloadURL() {
    local url="$1" authority host tld rest
    [[ "$url" =~ '^[Hh][Tt][Tt][Pp][Ss]?://([^/?#]+)' ]] || return 1
    authority="${match[1]}"
    rest="${url[${#MATCH}+1,-1]}"
    rest="${rest%%\#*}"            # a fragment never reaches the server
    [[ -z "$rest" || "$rest" == "/" ]] && return 1
    authority="${authority##*@}"   # drop any user:pass@
    host="${authority%%:*}"        # drop any :port
    [[ -n "$host" ]] || return 1
    [[ "$host" =~ '^([0-9]{1,3}\.){3}[0-9]{1,3}$' ]] && return 0
    [[ "$host" =~ '^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}$' ]] || return 1
    tld="${${host##*.}:l}"
    case "$tld" in
        pkg|mpkg|dmg|zip|tbz|tbz2|bz2|gz|tgz|xz|tar) return 1 ;;
    esac
    return 0
}

# Prints the final HTTP status code for $1 after following redirects, or 000
# if no response arrived (DNS failure, timeout, TLS error). Asks for only the
# first byte, and caps size and time for servers that ignore range requests
# and send the whole file anyway. -w still prints the status when curl gives
# up on either limit. Uses the same browser user agent as process_label.sh,
# since some vendors reject curl's default one.
DOWNLOAD_CHECK_UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
downloadURLStatus() {
    curl -A "$DOWNLOAD_CHECK_UA" -sL -o /dev/null -w '%{http_code}' -r 0-0 \
        --max-filesize 1048576 --connect-timeout 10 --max-time 20 "$1" 2>/dev/null
}

# True if the server says the file is gone (404 Not Found or 410 Gone). Only
# these count: a 403/429/5xx or no response is often bot protection, rate
# limiting or a temporary outage (especially from a CI runner's datacenter
# IP), and failing a label over that would hide versions that still resolve.
isDownloadURLNotFound() { # $1 status code
    [[ "$1" == 404 || "$1" == 410 ]]
}

# True if $1 could be a version number. process_label.sh already blanks
# values with newlines, URLs or query strings; this catches the other junk a
# broken scrape leaves: no digit at all ("h.t.t", "and", "agent",
# "portal/mac"), a leading dot from a cut-off number (".0.1.0"), HTML
# ("<a href=...>"), or a leaked HTTP header ("location: /nova/Nova%2014.1.zip").
# Clients compare this value against installed versions, so it's safer to
# fail the label than to publish something that isn't a version.
isPlausibleVersion() { # $1 version
    local v="$1"
    [[ "$v" == *[0-9]* ]] || return 1
    [[ "$v" == .* ]] && return 1
    [[ "$v" == *[\<\>]* ]] && return 1
    [[ "$v" =~ '^[A-Za-z-]+:[[:space:]]' ]] && return 1
    return 0
}

# A label counts as "dual arch" if it calls $(arch) or $(/usr/bin/arch) at
# all, regardless of whether it branches with an explicit i386/x86_64 case
# or just an else - both forms mean the resolved downloadURL can differ
# between architectures. We don't try to prove upfront that it *will*
# differ; we just resolve both and only keep the second one if it does.
isDualArchLabel() {
    grep -Eq '\$\((/usr/bin/)?arch\)' "$1"
}

# Many labels never set appNewVersion at all, so resolving them (network
# calls, possible timeouts) can only end in "missing appNewVersion". Check
# the label text up front, ignoring comment lines. versionFromGit sets
# appNewVersion itself, so count a call to it too.
labelSetsAppNewVersion() {
    grep -vE '^[[:space:]]*#' "$1" | grep -Eq 'appNewVersion|versionFromGit'
}

# Content fingerprint of the current Labels/ set: every filename+content pair,
# sorted by filename, hashed together into one digest. Changes if and only if
# a label was added, removed, or its content changed - deliberately not the
# upstream Installomator repo's HEAD SHA, which changes on any commit
# (docs, CI, the main script) whether or not fragments/labels was touched.
computeLabelsHash() {
    find "$LABELS_DIR" -type f -name "*.sh" -print0 \
        | LC_ALL=C sort -z \
        | xargs -0 shasum -a 256 \
        | shasum -a 256 \
        | awk '{print $1}'
}

# Writes label_status.csv and label_status.json: one record per label in
# Labels/ with its current name/appName/appNewVersion and a status holding
# either "success" or the failed_labels.json reason.
#
# label_status.json is {schemaVersion, generatedAt, labelsSHA256, labels: [...]}.
# labelsSHA256 fingerprints the whole Labels/ set so a client can tell whether
# its own copy of fragments/labels matches upstream as of this run: the
# SHA-256 of one "<label>\t<sha256 of label file>\n" line per Labels/*.sh,
# sorted bytewise by label. Unlike computeLabelsHash it holds no paths, so a
# client can compute the same value from its own files. Each
# record carries the label's current values: this run's output when the
# label resolved, otherwise the record from the previous label_status.json,
# so skipped or failing labels keep their last known values. (Never the
# newest-first-seen entry in TrackedLabelDetails: a version that was already
# seen once isn't appended again, so after a one-off mis-scrape the history's
# newest entry can stay wrong long after the label resolves correctly.)
# Alongside the label's settings, each record has:
#   timeStamp           when the current appNewVersion was first seen
#   checkedAt           when the label last resolved successfully
#   labelSHA256         SHA-256 of the label file that produced these values,
#                       so a client can tell whether its own copy matches
#   downloadURLi386, appNameI386, appNewVersionI386, i386Error
#                       Intel values, only when they differ (see the main loop)
#   signedURL           true when a download URL carries an expiring signature
#   osVersionDependent  true when the label checks the macOS version, so its
#                       values (resolved as macOS 27.2) may not suit older Macs
#
# Built from what's on disk rather than from this run's loop, since skipped
# (known-broken) labels are never resolved in a run but still belong in the
# snapshot - and so a --label run leaves it consistent with
# failed_labels.json too. Labels that have never resolved fall back to the
# literal name=/appName=/type=/expectedTeamID= assignments in the label file,
# when there is one.
generateStatusFiles() {
    local metaFile hashFile osDepFile tmpJSON tmpCSV
    metaFile=$(mktemp)
    hashFile=$(mktemp)
    osDepFile=$(mktemp)
    tmpJSON=$(mktemp)
    tmpCSV=$(mktemp)

    # label<TAB>name<TAB>appName<TAB>type<TAB>expectedTeamID for every label
    # file, skipping comment lines and anything computed (containing $).
    awk '
        function emit() { if (label != "") print label "\t" v["name"] "\t" v["appName"] "\t" v["type"] "\t" v["expectedTeamID"] }
        FNR == 1 {
            emit()
            label = FILENAME; sub(/.*\//, "", label); sub(/\.sh$/, "", label)
            split("", v)
        }
        /^[[:space:]]*#/ { next }
        match($0, /^[[:space:]]*(name|appName|type|expectedTeamID)="[^"$]*"/) {
            line = substr($0, RSTART, RLENGTH)
            sub(/^[[:space:]]*/, "", line)
            key = line; sub(/=.*/, "", key)
            if (!(key in v)) { val = line; sub(/^[^"]*"/, "", val); sub(/".*/, "", val); v[key] = val }
        }
        END { emit() }
    ' "$LABELS_DIR"/*.sh(N) > "$metaFile"

    # label<TAB>sha256 for every label file.
    local labelFile
    for labelFile in "$LABELS_DIR"/*.sh(N); do
        printf '%s\t%s\n' "${labelFile:t:r}" "$(shasum -a 256 "$labelFile" | awk '{print $1}')"
    done > "$hashFile"

    # Fingerprint of the whole set, from the lines above (see the header).
    local labelsSHA256
    labelsSHA256=$(LC_ALL=C sort "$hashFile" | shasum -a 256 | awk '{print $1}')

    # Labels that check the macOS version (installedOSversion, sw_vers or
    # is-at-least) outside a comment, one per line.
    awk '
        FNR == 1 { label = FILENAME; sub(/.*\//, "", label); sub(/\.sh$/, "", label) }
        /^[[:space:]]*#/ { next }
        /installedOSversion|sw_vers|is-at-least/ && !(label in seen) { seen[label] = 1; print label }
    ' "$LABELS_DIR"/*.sh(N) > "$osDepFile"

    local failedJSON='{}'
    [[ -f "$FAILED_LABELS_FILE" ]] && failedJSON=$(jq -c '.failed // {}' "$FAILED_LABELS_FILE")

    local jqStatus=0
    local prevStatusFile=/dev/null
    [[ -f "$STATUS_JSON_FILE" ]] && prevStatusFile="$STATUS_JSON_FILE"

    jq -n --rawfile meta "$metaFile" --rawfile hashes "$hashFile" --rawfile osDep "$osDepFile" \
        --argjson failed "$failedJSON" --arg now "$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")" --arg labelsSHA256 "$labelsSHA256" \
        --slurpfile run "$RUN_DETAILS_FILE" --slurpfile prev "$prevStatusFile" '
        def pick($tv; $fallback): if ($tv // "") != "" then $tv else $fallback end;
        # Same parameters process_label.sh treats as an expiring signature.
        def signed: test("[?&](sig|se|skoid|jwt|token|__token__|__gda__|hdnea|Signature|Expires|Key-Pair-Id|GoogleAccessId|AuthParam|X-Amz-[A-Za-z]+|X-Goog-[A-Za-z]+)=");
        ($run | map({(.label): .}) | add // {}) as $runDetails
        # The previous snapshot is a bare array before schemaVersion 2.
        | (($prev[0] // []) | if type == "object" then (.labels // []) else . end
           | map({(.label): .}) | add // {}) as $prevDetails
        | ($hashes | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}) as $labelHashes
        | ($osDep | split("\n") | map(select(. != "") | {(.): true}) | add // {}) as $osDependent
        |
        (reduce inputs as $t ({};
            . + {(input_filename | sub(".*/"; "") | sub("\\.json$"; "")): ($t | sort_by(.timeStamp))}
        )) as $tracked
        | {
            schemaVersion: 2,
            generatedAt: $now,
            labelsSHA256: $labelsSHA256,
            labels: [ $meta | split("\n")[] | select(. != "") | split("\t") as [$label, $name, $appName, $type, $teamID]
                | ($runDetails[$label]) as $r
                | ($prevDetails[$label]) as $p
                | ($tracked[$label] // []) as $hist
                | ($r // $p // ($hist | last) // {}) as $cur
                | ($cur.appNewVersion // "") as $version
                | ([$cur.downloadURL, $cur.downloadURLi386] | map(select((. // "") != "")) | any(signed)) as $isSigned
                | {
                    label: $label,
                    name: pick($cur.name; $name),
                    appName: pick($cur.appName; $appName),
                    appNewVersion: $version,
                    timeStamp: (([$hist[] | select(.appNewVersion == $version)] | first | .timeStamp) // $cur.timeStamp // ""),
                    checkedAt: (if $r then $r.timeStamp elif $p then ($p.checkedAt // "") else "" end),
                    status: (if $failed[$label] then $failed[$label].reason
                             elif $version != "" then "success"
                             else "not yet tracked" end),
                    labelSHA256: (if $r then ($labelHashes[$label] // "") elif $p then ($p.labelSHA256 // "") else "" end),
                    downloadURL: ($cur.downloadURL // "")
                  }
                + (if ($cur.downloadURLi386 // "") != "" then {downloadURLi386: $cur.downloadURLi386} else {} end)
                + (if $cur | has("appNameI386") then {appNameI386: $cur.appNameI386} else {} end)
                + (if ($cur.appNewVersionI386 // "") != "" then {appNewVersionI386: $cur.appNewVersionI386} else {} end)
                + (if ($cur.i386Error // "") != "" then {i386Error: $cur.i386Error} else {} end)
                + (if $isSigned then {signedURL: true} else {} end)
                + (if $osDependent[$label] then {osVersionDependent: true} else {} end)
                + {
                    expectedTeamID: pick($cur.expectedTeamID; $teamID),
                    type: pick($cur.type; $type)
                  }
                # The other label settings, after the fields above so their
                # order stays the same.
                + ($cur
                   | del(.label, .name, .appName, .appNewVersion, .timeStamp, .checkedAt, .status,
                         .labelSHA256, .downloadURL, .downloadURLi386, .appNameI386, .appNewVersionI386,
                         .i386Error, .signedURL, .osVersionDependent, .expectedTeamID, .type))
              ]
          }
    ' "$TRACKED_DIR"/*.json(N) > "$tmpJSON" || jqStatus=$?
    rm -f "$metaFile" "$hashFile" "$osDepFile"

    if [[ $jqStatus -eq 0 ]]; then
        jq -r '
            (["label", "name", "appName", "appNewVersion", "timeStamp", "status"] as $cols
             | $cols, (.labels[] | [.[$cols[]]]))
            | @csv
        ' "$tmpJSON" > "$tmpCSV" || jqStatus=$?
    fi

    if [[ $jqStatus -ne 0 ]]; then
        echo "FAILED to generate $STATUS_CSV_FILE / $STATUS_JSON_FILE" >&2
        rm -f "$tmpJSON" "$tmpCSV"
        return
    fi

    local tmpFile destFile
    for tmpFile destFile in "$tmpCSV" "$STATUS_CSV_FILE" "$tmpJSON" "$STATUS_JSON_FILE"; do
        if [[ -f "$destFile" ]] && cmp -s "$tmpFile" "$destFile"; then
            rm -f "$tmpFile"
        else
            mv "$tmpFile" "$destFile"
        fi
    done
}

# --label targets one label for ad hoc testing/debugging - always run it
# regardless of failed-label history, and never let it perturb the shared
# hash/retry-timer state (only a full run legitimately re-validates the
# whole set).
bypassBlacklist=0
isFullRun=1
if [[ -n "$only_label" ]]; then
    bypassBlacklist=1
    isFullRun=0
fi

if [[ -f "$FAILED_LABELS_FILE" ]]; then
    failedState=$(<"$FAILED_LABELS_FILE")
else
    failedState='{"labelsHash":"","lastFullRetry":"1970-01-01T00:00:00Z","failed":{}}'
fi

currentLabelsHash=$(computeLabelsHash)
storedHash=$(printf '%s\n' "$failedState" | jq -r '.labelsHash // ""')
lastFullRetry=$(printf '%s\n' "$failedState" | jq -r '.lastFullRetry // "1970-01-01T00:00:00Z"')

forceFullRetry=0
if [[ $isFullRun -eq 1 ]]; then
    if [[ "$storedHash" != "$currentLabelsHash" ]]; then
        forceFullRetry=1
        log "Labels set changed since last run, clearing failed-label cache"
    else
        nowEpoch=$(date -u +%s)
        lastRetryEpoch=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$lastFullRetry" +%s 2>/dev/null || echo 0)
        if [[ $((nowEpoch - lastRetryEpoch)) -ge $FORCE_RETRY_INTERVAL_SECS ]]; then
            forceFullRetry=1
            log "Weekly safety-valve retry triggered (last full retry was $lastFullRetry)"
        fi
    fi
fi

# A full retry starts the failed map over, so labels that now resolve (or
# were removed from Labels/) drop out of it. previousFailed keeps the old
# entries so a label that's still failing keeps its original firstSeen.
previousFailed=$(printf '%s\n' "$failedState" | jq -c '.failed // {}')
if [[ $forceFullRetry -eq 1 ]]; then
    skipSet='{}'
    newFailedMap='{}'
else
    skipSet="$previousFailed"
    newFailedMap="$skipSet"
fi

# Records $1 as failed with reason $2, keeping firstSeen from this run's map
# or, after a full-retry reset, from the map as it was before this run.
recordFailure() { # $1 label, $2 reason
    newFailedMap=$(printf '%s\n' "$newFailedMap" | jq -c --argjson prev "$previousFailed" --arg l "$1" --arg reason "$2" --arg now "$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")" '
        .[$l] = {reason: $reason, firstSeen: (.[$l].firstSeen // $prev[$l].firstSeen // $now), lastSeen: $now}
    ')
}

newCount=0
staticCount=0
unchangedCount=0
failCount=0
skippedCount=0
totalCount=${#labelFiles[@]}

for labelFile in "${labelFiles[@]}"; do
    label="${labelFile:t:r}"

    if [[ $bypassBlacklist -eq 0 ]] && printf '%s\n' "$skipSet" | jq -e --arg l "$label" 'has($l)' >/dev/null 2>&1; then
        log "[$label] skipping (previously failed, no upstream changes)"
        # Entries recorded before the appNewVersion pre-check existed carry a
        # generic "missing appNewVersion" reason - correct it while skipping.
        if ! labelSetsAppNewVersion "$labelFile"; then
            newFailedMap=$(printf '%s\n' "$newFailedMap" | jq --arg l "$label" --arg reason "label does not set appNewVersion" --arg now "$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")" '
                if .[$l].reason == $reason then . else .[$l] = {reason: $reason, firstSeen: (.[$l].firstSeen // $now), lastSeen: $now} end
            ')
        fi
        skippedCount=$((skippedCount + 1))
        continue
    fi

    if ! labelSetsAppNewVersion "$labelFile"; then
        echo "[$label] FAILED: label does not set appNewVersion" >&2
        recordFailure "$label" "label does not set appNewVersion"
        failCount=$((failCount + 1))
        continue
    fi

    log "[$label] processing..."

    outFile=$(mktemp)
    runLabelWithTimeout "$labelFile" "$outFile"
    exitStatus=$?
    jsonOutput=$(<"$outFile")
    rm -f "$outFile"

    if [[ $exitStatus -ne 0 || -z "$jsonOutput" ]]; then
        # 142 = 128 + SIGALRM (14), from the alarm() in runLabelWithTimeout.
        # Any other non-zero status is the label's own cleanupAndExit code.
        if [[ $exitStatus -eq 142 ]]; then
            reason="timed out after ${TIMEOUT_SECS}s"
        elif [[ $exitStatus -eq 0 ]]; then
            reason="label exited without a result (exit 0)"
        else
            reason="resolve failed (exit $exitStatus)"
        fi
        echo "[$label] FAILED: $reason" >&2
        recordFailure "$label" "$reason"
        failCount=$((failCount + 1))
        continue
    fi

    if ! printf '%s\n' "$jsonOutput" | jq empty >/dev/null 2>&1; then
        echo "[$label] FAILED: invalid JSON output" >&2
        recordFailure "$label" "invalid JSON output"
        failCount=$((failCount + 1))
        continue
    fi

    appNewVersion=$(printf '%s\n' "$jsonOutput" | jq -r '.appNewVersion // empty')
    downloadURL=$(printf '%s\n' "$jsonOutput" | jq -r '.downloadURL // empty')

    if [[ -z "$appNewVersion" || -z "$downloadURL" ]]; then
        if [[ -z "$appNewVersion" && -z "$downloadURL" ]]; then
            missingReason="missing appNewVersion and downloadURL"
        elif [[ -z "$appNewVersion" ]]; then
            missingReason="missing appNewVersion"
        else
            missingReason="missing downloadURL"
        fi
        echo "[$label] FAILED: $missingReason" >&2
        recordFailure "$label" "$missingReason"
        failCount=$((failCount + 1))
        continue
    fi

    if ! isPlausibleVersion "$appNewVersion"; then
        echo "[$label] FAILED: invalid appNewVersion '$appNewVersion'" >&2
        recordFailure "$label" "invalid appNewVersion"
        failCount=$((failCount + 1))
        continue
    fi

    if ! isValidDownloadURL "$downloadURL"; then
        echo "[$label] FAILED: invalid downloadURL '$downloadURL'" >&2
        recordFailure "$label" "invalid downloadURL"
        failCount=$((failCount + 1))
        continue
    fi

    # The label resolved, but the link it gave may be dead: a vendor removed
    # the file, or the scrape built a plausible URL that was never real.
    downloadStatus=$(downloadURLStatus "$downloadURL")
    if isDownloadURLNotFound "$downloadStatus"; then
        echo "[$label] FAILED: downloadURL not found (HTTP $downloadStatus) '$downloadURL'" >&2
        recordFailure "$label" "downloadURL not found (HTTP $downloadStatus)"
        failCount=$((failCount + 1))
        continue
    fi
    log "[$label] downloadURL check: HTTP $downloadStatus"

    # Resolved successfully - make sure it's not lingering in the failed map
    # (e.g. a --label run retrying something the bulk run had blacklisted).
    newFailedMap=$(printf '%s\n' "$newFailedMap" | jq --arg l "$label" 'del(.[$l])')

    # This run resolved the label natively (arm64 on the Apple Silicon hosts
    # this is expected to run on). If the label also branches on arch, do a
    # second pass under Rosetta to capture the Intel values alongside it:
    # downloadURLi386, plus appNameI386 and appNewVersionI386 when the Intel
    # appName or version differs from the arm64 one. When the Intel pass
    # fails, i386Error records why (a label that requires Apple silicon exits
    # here), so a client on an Intel Mac knows not to use the arm64 values.
    if isDualArchLabel "$labelFile"; then
        log "[$label] dual-arch label, resolving x86_64/i386 variant..."
        i386OutFile=$(mktemp)
        runLabelWithTimeout "$labelFile" "$i386OutFile" x86_64
        i386ExitStatus=$?
        i386JsonOutput=$(<"$i386OutFile")
        rm -f "$i386OutFile"

        i386Error=""
        if [[ $i386ExitStatus -eq 142 ]]; then
            i386Error="timed out after ${TIMEOUT_SECS}s"
        elif [[ $i386ExitStatus -ne 0 ]]; then
            i386Error="resolve failed (exit $i386ExitStatus)"
        elif [[ -z "$i386JsonOutput" ]]; then
            i386Error="label exited without a result (exit 0)"
        elif ! printf '%s\n' "$i386JsonOutput" | jq empty >/dev/null 2>&1; then
            i386Error="invalid JSON output"
        else
            appNewVersionI386=$(printf '%s\n' "$i386JsonOutput" | jq -r '.appNewVersion // empty')
            if [[ -z "$appNewVersionI386" ]]; then
                i386Error="missing appNewVersion"
            elif ! isPlausibleVersion "$appNewVersionI386"; then
                i386Error="invalid appNewVersion"
            elif [[ -z "$(printf '%s\n' "$i386JsonOutput" | jq -r '.downloadURL // empty')" ]]; then
                i386Error="missing downloadURL"
            fi
        fi

        if [[ -n "$i386Error" ]]; then
            echo "[$label] WARN: failed to resolve x86_64/i386 variant: $i386Error" >&2
            jsonOutput=$(printf '%s\n' "$jsonOutput" | jq --arg e "$i386Error" '. + {i386Error: $e}')
        else
            # appName and appNewVersion are recorded only when they differ from
            # the arm64 values. An empty Intel appName is still recorded when
            # arm64 has one, since it means "use name.app" on Intel.
            jsonOutput=$(printf '%s\n' "$jsonOutput" | jq --argjson i "$i386JsonOutput" '
                . + (if ($i.appName // "") != (.appName // "") then {appNameI386: ($i.appName // "")} else {} end)
                  + (if ($i.appNewVersion // "") != (.appNewVersion // "") then {appNewVersionI386: $i.appNewVersion} else {} end)
            ')

            downloadURLi386=$(printf '%s\n' "$i386JsonOutput" | jq -r '.downloadURL // empty')
            i386Status=""
            if [[ -n "$downloadURLi386" && "$downloadURLi386" != "$downloadURL" ]] && isValidDownloadURL "$downloadURLi386"; then
                i386Status=$(downloadURLStatus "$downloadURLi386")
            fi
            if [[ -n "$downloadURLi386" ]] && ! isValidDownloadURL "$downloadURLi386"; then
                echo "[$label] WARN: ignoring invalid downloadURLi386 '$downloadURLi386'" >&2
            elif isDownloadURLNotFound "$i386Status"; then
                # The arm64 download works, so keep tracking the label, just
                # without recording a dead Intel link.
                echo "[$label] WARN: ignoring downloadURLi386, not found (HTTP $i386Status) '$downloadURLi386'" >&2
            elif [[ -n "$downloadURLi386" && "$downloadURLi386" != "$downloadURL" ]]; then
                jsonOutput=$(printf '%s\n' "$jsonOutput" | jq --arg u "$downloadURLi386" '. + {downloadURLi386: $u}')
                log "[$label] captured downloadURLi386: $downloadURLi386"
            else
                log "[$label] x86_64 pass produced no distinct downloadURL, skipping downloadURLi386"
            fi
        fi
    fi

    # Read current tracked content without touching disk, so --dry-run never
    # creates a file (not even an empty [] placeholder) for a label that
    # doesn't have one yet.
    trackedFile="$TRACKED_DIR/$label.json"
    if [[ -f "$trackedFile" ]]; then
        currentTracked=$(<"$trackedFile")
    else
        currentTracked="[]"
    fi

    # A label that scrapes its version from a redirect URL can pick up a
    # stray number from a signed CDN query string instead (the JetBrains
    # labels' sed matched "-8-" inside the CloudFront signature). Reject a
    # bare dotless version when the last tracked one was dotted, so labels
    # whose versions really are whole numbers are unaffected. The signature
    # changes from request to request, so just skip this run rather than
    # adding the label to failed_labels.json.
    lastVersion=$(printf '%s\n' "$currentTracked" | jq -r 'if length > 0 then (sort_by(.timeStamp) | last | .appNewVersion // empty) else empty end')
    if [[ "$appNewVersion" != *.* && "$lastVersion" == *.* ]]; then
        echo "[$label] WARN: ignoring appNewVersion '$appNewVersion' (no dot, previous was '$lastVersion'), likely mis-parsed" >&2
        failCount=$((failCount + 1))
        continue
    fi

    # Every check passed, so this run's output is the label's current state:
    # keep all of it for label_status.json, and only the tracked fields for
    # TrackedLabelDetails. (A run rejected above never gets here, so the
    # snapshot keeps the label's last good values rather than this run's.)
    printf '%s\n' "$jsonOutput" | jq -c . >> "$RUN_DETAILS_FILE"
    jsonOutput=$(printf '%s\n' "$jsonOutput" | jq --argjson keys "$TRACKED_KEYS" 'with_entries(select(.key as $k | $keys | index($k)))')

    alreadyTracked=$(printf '%s\n' "$currentTracked" | jq --arg v "$appNewVersion" 'any(.[]; .appNewVersion == $v)')

    tmpFile=$(mktemp)
    if [[ "$alreadyTracked" == "true" ]]; then
        log "[$label] version $appNewVersion already tracked"
        unchangedCount=$((unchangedCount + 1))
        # Re-verify sort order even when nothing new was found, so a file
        # that somehow got out of order (manual edit, backfill, merge) heals
        # on the next run instead of only ever being sorted on new writes.
        # Also back-fill downloadURLi386 onto the matching entry if this run
        # resolved one and it wasn't captured previously - an i386 URL is
        # only ever discoverable while that version is still current, so
        # this is the one field worth patching onto an existing record.
        jqStatus=0
        printf '%s\n' "$currentTracked" | jq -S --argjson entry "$jsonOutput" --arg v "$appNewVersion" '
            map(
                if .appNewVersion == $v
                    and ($entry | has("downloadURLi386"))
                    and ((.downloadURLi386 // "") == "")
                then . + {downloadURLi386: $entry.downloadURLi386}
                else .
                end
            ) | sort_by(.timeStamp)
        ' > "$tmpFile" || jqStatus=$?
    else
        # Some labels (e.g. 1password8) never redirect to a version-specific
        # download URL - they just always point at "latest". For those, the
        # previous entry's downloadURL is stale the moment a newer version
        # ships (it now downloads the new version, not the one it's recorded
        # against). Detect that case by comparing against the most recently
        # tracked entry: if its downloadURL is identical to what we just
        # resolved, still append the new entry - the version and timeStamp
        # history is worth keeping - but strip downloadURL/downloadURLi386
        # from the previous entry, so only the newest entry ever carries a
        # download link. A label that does produce version-pinned URLs will
        # never match here, so this only ever affects the static-URL pattern.
        lastDownloadURL=$(printf '%s\n' "$currentTracked" | jq -r 'if length > 0 then (sort_by(.timeStamp) | last | .downloadURL // empty) else empty end')

        if [[ -n "$lastDownloadURL" && "$lastDownloadURL" == "$downloadURL" ]]; then
            echo "[$label] new version: $appNewVersion (static downloadURL unchanged, stripping URLs from previous entry)"
            staticCount=$((staticCount + 1))
            jqStatus=0
            printf '%s\n' "$currentTracked" | jq -S --argjson entry "$jsonOutput" '
                (sort_by(.timeStamp)) as $sorted
                | ($sorted[:-1] + [$sorted[-1] | del(.downloadURL, .downloadURLi386)] + [$entry])
                | sort_by(.timeStamp)
            ' > "$tmpFile" || jqStatus=$?
        else
            echo "[$label] new version: $appNewVersion"
            newCount=$((newCount + 1))
            jqStatus=0
            printf '%s\n' "$currentTracked" | jq -S --argjson entry "$jsonOutput" '. + [$entry] | sort_by(.timeStamp)' > "$tmpFile" || jqStatus=$?
        fi
    fi

    if [[ $jqStatus -ne 0 ]]; then
        echo "[$label] FAILED to update $trackedFile" >&2
        rm -f "$tmpFile"
        failCount=$((failCount + 1))
        continue
    fi

    if [[ $dry_run -eq 1 ]] || cmp -s "$tmpFile" "$trackedFile" 2>/dev/null; then
        rm -f "$tmpFile"
    else
        mv "$tmpFile" "$trackedFile"
    fi
done

echo ""
echo "Done. $totalCount labels processed: $newCount new, $staticCount static-URL (previous entry URLs stripped), $unchangedCount unchanged, $failCount failed, $skippedCount skipped (known-broken)."

if [[ $dry_run -eq 0 ]]; then
    if [[ $isFullRun -eq 1 ]]; then
        newHash="$currentLabelsHash"
        newLastFullRetry="$lastFullRetry"
        [[ $forceFullRetry -eq 1 ]] && newLastFullRetry=$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")
    else
        # A --label run only checked one label - it must not overwrite the
        # hash/retry-timer fields, which only a full run can legitimately
        # attest to (they mean "the whole set was checked as of here").
        newHash="$storedHash"
        newLastFullRetry="$lastFullRetry"
    fi

    newState=$(jq -n -S --arg hash "$newHash" --arg lastFullRetry "$newLastFullRetry" --argjson failed "$newFailedMap" \
        '{labelsHash: $hash, lastFullRetry: $lastFullRetry, failed: $failed}')

    tmpStateFile=$(mktemp)
    printf '%s\n' "$newState" > "$tmpStateFile"
    if [[ -f "$FAILED_LABELS_FILE" ]] && cmp -s "$tmpStateFile" "$FAILED_LABELS_FILE"; then
        rm -f "$tmpStateFile"
    else
        mv "$tmpStateFile" "$FAILED_LABELS_FILE"
    fi

    generateStatusFiles
fi

if [[ $failCount -eq $totalCount && $totalCount -gt 0 ]]; then
    exit 1
fi

exit 0
