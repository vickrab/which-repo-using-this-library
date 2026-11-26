#!/usr/bin/env bash
# Usage: GITLAB_URL=https://gitlab.example.com bash gitlab_package_map.sh [PACKAGE_ID] > report.csv
# Requires Bash, curl and jq. For unattended runs, set GITLAB_TOKEN (read_api).
# Progress goes to stderr. Set FAIL_FAST=1 to stop on the first scan error.
set -euo pipefail

# Native Windows jq can emit CRLF even when piped into a Bash read loop.
if [[ $OSTYPE == msys* || $OSTYPE == cygwin* ]]; then
    jq() { command jq "$@" | sed 's/\r$//'; }
fi

: "${GITLAB_URL:?Set GITLAB_URL to the base URL of your GitLab instance}"
if (( $# > 1 )); then
    printf 'Usage: bash %s [PACKAGE_ID]\n' "${0##*/}" >&2
    exit 2
fi
package_id=${1-${PACKAGE_ID:-}}
if (( $# == 0 )) && [[ -z $package_id && -t 0 ]]; then
    IFS= read -rp 'NuGet package ID: ' package_id || exit 2
fi
if [[ -z $package_id || $package_id == *[[:space:][:cntrl:]]* ]]; then
    printf 'Provide one NuGet package ID without spaces, as an argument or via PACKAGE_ID.\n' >&2
    exit 2
fi
base=${GITLAB_URL%/}
api="${base%/api/v4}/api/v4"
fail_fast=${FAIL_FAST:-0}
case "$fail_fast" in
    0|1) ;;
    *) printf 'FAIL_FAST must be 0 or 1.\n' >&2; exit 2 ;;
esac

progress() {
    printf '[+%ss] %s\n' "$SECONDS" "$*" >&2
}

jq -nr --arg pkg "$package_id" \
    '["repo_link","project_fullpath","branch",($pkg + " (true/false)"),("version (" + $pkg + ")")] | @csv'
if [[ -z ${GITLAB_TOKEN:-} ]]; then
    IFS= read -rsp 'GitLab read_api token: ' GITLAB_TOKEN </dev/tty
    printf '\n' >&2
fi
: "${GITLAB_TOKEN:?A GitLab token is required}"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

get() {
    local url=$1 endpoint=${1%%\?*} metadata code reason
    # Relative output names also work with native Windows curl under Git Bash.
    if ! metadata=$(cd -- "$work" && {
        : > body && : > headers &&
        curl -q --silent --show-error --retry 3 --retry-max-time 180 --max-time 120 --connect-timeout 15 --globoff \
            --request GET --dump-header headers --output body \
            --write-out '%{http_code} %{content_type}' --header @- --url "$url" \
            <<<"PRIVATE-TOKEN: $GITLAB_TOKEN"
    }); then
        printf 'GET %s failed (curl or local I/O error).\n' "$endpoint" >&2
        return 1
    fi
    metadata=${metadata%$'\r'}
    code=${metadata%% *}
    case "$code" in
        200)  reason='' ;;
        3??)  reason='redirect; check the canonical GitLab URL and any SSO proxy' ;;
        401)  reason='authentication failed; check the token' ;;
        403)  reason='access denied; check token scope and project access' ;;
        404)  reason='endpoint or resource unavailable; check the GitLab URL and access' ;;
        *)    reason='expected HTTP 200' ;;
    esac
    if [[ -z $reason ]]; then
        if [[ ! -s $work/body ]]; then
            reason='empty or missing response body'
        elif [[ ${metadata#* } == text/html* ]]; then
            reason='received HTML; check the GitLab URL and any sign-in proxy'
        fi
    fi
    if [[ -n $reason ]]; then
        printf 'GET %s -> HTTP %s (%s).\n' "$endpoint" "$code" "$reason" >&2
        return 1
    fi
}

# Emit one JSON object per item across all pages. Reuse only the query string
# from GitLab's next link, keeping every request on the configured endpoint.
list_items() {
    local endpoint="$api/$1" query="per_page=100${2:+&$2}" label=$3 page=1 next
    local count total=0 last_id=0 new_id first_key param
    local -a defaults
    IFS='&' read -r -a defaults <<< "$query"
    : > "$work/seen_queries" || return 1
    : > "$work/seen_starts" || return 1
    while :; do
        if grep -Fqx -e "$query" "$work/seen_queries"; then
            progress "ERROR  $label: repeated pagination query before page $page."
            return 1
        fi
        printf '%s\n' "$query" >> "$work/seen_queries" || return 1
        progress "$label (page $page)"
        get "$endpoint?$query" || return 1
        if ! jq -cs 'if length == 1 and (.[0] | type) == "array"
                     then .[0][] else error("Expected a GitLab list") end' \
                < "$work/body" > "$work/page_items" 2>/dev/null; then
            printf 'GET %s -> HTTP 200 (expected a JSON array from GitLab).\n' "$endpoint" >&2
            return 1
        fi
        count=$(wc -l < "$work/page_items") || return 1
        if [[ $1 == projects ]]; then
            # IDs must strictly increase within and across pages (order_by=id&sort=asc).
            if ! new_id=$(jq -n --argjson last "$last_id" 'reduce inputs as $p
                ($last; if ($p.id | type) == "number" and $p.id > .
                        then $p.id else error("project IDs did not advance") end)' \
                    < "$work/page_items"); then
                progress "ERROR  Project IDs repeated or out of order on page $page."
                return 1
            fi
            last_id=$new_id
            total=$((total + count))
            progress "Project page $page: $count projects received, $total unique projects so far."
        elif (( count > 0 )); then
            # A proxy can replay a page even when its next URL changes.
            first_key=$(jq -c '.[0] | (.path // .name)' < "$work/body") || return 1
            if grep -Fqx -e "$first_key" "$work/seen_starts"; then
                progress "ERROR  $label: page $page repeats a previous starting item."
                return 1
            fi
            printf '%s\n' "$first_key" >> "$work/seen_starts" || return 1
        fi
        cat "$work/page_items" || return 1
        next=$(awk '/^HTTP\// {link=""} tolower($0) ~ /^link:/ {link=link "," $0} END {print link}' \
                < "$work/headers" | tr ',' '\n' |
            sed -nE 's/^[^<]*<([^>]+)>;[[:space:]]*rel="next".*/\1/p') || return 1
        [[ -n $next ]] || return 0
        if (( count == 0 )) || [[ $next != *\?* || $next == *$'\n'* ]]; then
            progress "ERROR  $label: inconsistent next-page link at page $page."
            return 1
        fi
        query=${next#*\?}
        for param in "${defaults[@]}"; do
            [[ "&$query&" == *"&${param%%=*}="* ]] || query+="&$param"
        done
        page=$((page + 1))
    done
}

scan_branch() {
    local repo="$1/repository" commit="$2" blob path lock_count lock_no=0
    list_items "$repo/tree" "recursive=true&pagination=keyset&ref=$commit" 'Listing file paths' |
        jq -r 'select(.type == "blob" and .name == "packages.lock.json")
               | [.id, .path] | @tsv' > "$work/locks" || return 1

    # No output means there is no lock file. A scanned lock with no match
    # produces one empty line, which the caller records as false.
    [[ -s $work/locks ]] || return 0
    lock_count=$(wc -l < "$work/locks") || return 1
    > "$work/versions" || return 1
    while IFS=$'\t' read -r blob path; do
        lock_no=$((lock_no + 1))
        progress "Lock file $lock_no/$lock_count  $path"
        [[ $blob =~ ^[[:xdigit:]]+$ ]] || { progress "Invalid blob ID for $path"; return 1; }
        if [[ -f $cache/blob-$blob ]]; then
            cat "$cache/blob-$blob" >> "$work/versions" || return 1
            continue
        fi
        get "$api/$repo/blobs/$blob/raw" || return 1
        # Search package IDs in each framework, including transitive packages.
        if ! jq -cs --arg pkg "$package_id" '
            if length != 1 or (.[0].dependencies | type) != "object"
            then error("Invalid NuGet lock file") else .[0].dependencies end
            | .[] | if type == "object" then to_entries[]
                    else error("Invalid framework dependencies") end
            | select((.key | ascii_downcase) == ($pkg | ascii_downcase))
            | select(.value.type != "Project")
            | .value.resolved
            | if type == "string" and length > 0 then .
              else error("Missing resolved version") end
        ' < "$work/body" > "$work/new_blob"; then
            printf 'Could not read package versions in %s\n' "$path" >&2
            return 1
        fi
        mv "$work/new_blob" "$cache/blob-$blob" || return 1
        cat "$cache/blob-$blob" >> "$work/versions" || return 1
    done < "$work/locks"
    jq -rs 'unique | join("|")' < "$work/versions"
}

row() {
    jq -nr --arg url "$1" --arg project "$2" --arg branch "$3" --arg versions "$4" \
        '[$url, $project, $branch, ($versions != ""), $versions] | @csv'
    rows=$((rows + 1))
}

scan_error() {
    errors=$((errors + 1))
    progress "ERROR  $1"
    if [[ $fail_fast == 1 ]]; then
        progress "Stopped on first scan error. CSV rows written: $rows."
        exit 1
    fi
}

if ! list_items projects 'pagination=keyset&order_by=id&sort=asc' 'Listing projects' |
        jq -r '[.id, .web_url, .path_with_namespace] | @tsv' > "$work/projects"; then
    progress 'ERROR  Could not list projects. Scan stopped before checking any repository.'
    exit 1
fi

project_count=$(wc -l < "$work/projects")
project_no=0
rows=0
errors=0
while IFS=$'\t' read -r id url project; do
    project_no=$((project_no + 1))
    progress "Project $project_no/$project_count  $project"
    if ! list_items "projects/$id/repository/branches" '' 'Listing branches to identify protected branches' |
            jq -r 'if (.protected | type) != "boolean" then error("Missing branch protection status")
                   else select(.protected) | [.name, .commit.id] | @tsv end' > "$work/branches"; then
        scan_error "Skipped $project (could not list branches)"
        continue
    fi
    if [[ ! -s $work/branches ]]; then
        progress "Skipped $project (no protected branches)."
        continue
    fi
    branch_count=$(wc -l < "$work/branches")
    cache=$(mktemp -d "$work/project.XXXXXXXX")
    branch_no=0
    while IFS=$'\t' read -r branch commit; do
        branch_no=$((branch_no + 1))
        progress "Protected branch $branch_no/$branch_count  $project [$branch]"
        if [[ ! $commit =~ ^[[:xdigit:]]+$ ]]; then
            scan_error "Invalid commit ID for $project [$branch]"
            continue
        fi
        result="$cache/commit-$commit"
        if [[ -f $result ]]; then
            progress "Reusing scan for the same commit."
        elif scan_branch "projects/$id" "$commit" > "$work/new_commit"; then
            mv "$work/new_commit" "$result"
        else
            scan_error "Skipped $project [$branch] (incomplete scan)"
            continue
        fi
        if [[ ! -s $result ]]; then
            progress "Skipped $project [$branch] (no packages.lock.json)."
            continue
        fi
        IFS= read -r versions < "$result"
        row "$url" "$project" "$branch" "$versions"
        progress "CSV row $rows written. $package_id: ${versions:-absent}."
    done < "$work/branches"
    rm -rf -- "$cache"
done < "$work/projects"
progress "Finished. Projects checked: $project_no. CSV rows written: $rows. Errors: $errors."
[[ $errors == 0 ]]
