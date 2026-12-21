#!/usr/bin/env bash
# Batch replace push mirroring setting of all applicable repositories in a GitLab namespace
#
# Copyright 2025 林博仁(Buo-ren Lin) <buo.ren.lin@gmail.com>
# SPDX-License-Identifier: AGPL-3.0-or-later

GITLAB_NAMESPACE="${GITLAB_NAMESPACE:-"${USER:-"**UNSET**"}"}"
GITHUB_NAMESPACE="${GITHUB_NAMESPACE:-"${GITLAB_NAMESPACE}"}"
GITLAB_API_ENDPOINT="${GITLAB_API_ENDPOINT:-https://gitlab.com/api/v4}"
GITHUB_API_ENDPOINT="${GITHUB_API_ENDPOINT:-https://api.github.com}"
PAGINATION_ENTRIES="${PAGINATION_ENTRIES:-100}"
RATE_LIMIT_MAX_RETRIES="${RATE_LIMIT_MAX_RETRIES:-5}"

printf \
    'Info: Configuring the defensive interpreter behaviors...\n'
set_opts=(
    # Terminate script execution when an unhandled error occurs
    -o errexit
    -o errtrace

    # Terminate script execution when an unset parameter variable is
    # referenced
    -o nounset
)
if ! set "${set_opts[@]}"; then
    printf \
        'Error: Unable to configure the defensive interpreter behaviors.\n' \
        1>&2
    exit 1
fi

printf \
    'Info: Checking the existence of the required commands...\n'
required_commands=(
    cat
    curl
    date

    # For parsing the curl command's output
    grep
    sed

    jq
    mktemp
    realpath
    rm
    sleep
)
flag_required_command_check_failed=false
for command in "${required_commands[@]}"; do
    if ! command -v "${command}" >/dev/null; then
        flag_required_command_check_failed=true
        printf \
            'Error: This program requires the "%s" command to be available in your command search PATHs.\n' \
            "${command}" \
            1>&2
    fi
done
if test "${flag_required_command_check_failed}" == true; then
    printf \
        'Error: Required command check failed, please check your installation.\n' \
        1>&2
    exit 1
fi

printf \
    'Info: Configuring the convenience variables...\n'
if test -v BASH_SOURCE; then
    # Convenience variables may not need to be referenced
    # shellcheck disable=SC2034
    {
        printf \
            'Info: Determining the absolute path of the program...\n'
        if ! script="$(
            realpath \
                --strip \
                "${BASH_SOURCE[0]}"
            )"; then
            printf \
                'Error: Unable to determine the absolute path of the program.\n' \
                1>&2
            exit 1
        fi
        script_dir="${script%/*}"
        script_filename="${script##*/}"
        script_name="${script_filename%%.*}"
    }
fi
# Convenience variables may not need to be referenced
# shellcheck disable=SC2034
{
    script_basecommand="${0}"
    script_args=("${@}")
}

printf \
    'Info: Setting the ERR trap...\n'
trap_err(){
    printf \
        'Error: The program prematurely terminated due to an unhandled error.\n' \
        1>&2
    exit 99
}
if ! trap trap_err ERR; then
    printf \
        'Error: Unable to set the ERR trap.\n' \
        1>&2
    exit 1
fi

parse_rate_limit_headers(){
    local header_file="${1}"; shift

    if test -z "${header_file}"; then
        printf \
            'Error: The header file path must not be empty.\n' \
            1>&2
        return 1
    fi

    local line
    local http_status_code=''
    local retry_after=''
    local ratelimit_remaining=''
    local ratelimit_reset=''
    local regex_http_status='^HTTP/[0-9.]+[[:space:]]+([0-9]{3})'
    local regex_trim='^[[:space:]]*(.*[^[:space:]])[[:space:]]*$'

    while IFS= read -r line || test -n "${line}"; do
        line="${line%$'\r'}"

        if [[ "${line}" =~ ${regex_http_status} ]]; then
            http_status_code="${BASH_REMATCH[1]}"
            retry_after=''
            ratelimit_remaining=''
            ratelimit_reset=''
            continue
        fi

        if test "${line}" == "${line#*:}"; then
            continue
        fi

        local header_name="${line%%:*}"
        local header_value="${line#*:}"
        header_name="${header_name,,}"

        if [[ "${header_value}" =~ ${regex_trim} ]]; then
            header_value="${BASH_REMATCH[1]}"
        else
            header_value=''
        fi

        case "${header_name}" in
            retry-after)
                retry_after="${header_value}"
            ;;
            x-ratelimit-remaining)
                ratelimit_remaining="${header_value}"
            ;;
            x-ratelimit-reset)
                ratelimit_reset="${header_value}"
            ;;
        esac
    done < "${header_file}"

    printf \
        '%s\x1f%s\x1f%s\x1f%s\n' \
        "${http_status_code}" \
        "${retry_after}" \
        "${ratelimit_remaining}" \
        "${ratelimit_reset}"
}

calculate_rate_limit_wait_seconds(){
    local retry_after="${1}"; shift
    local ratelimit_remaining="${1}"; shift
    local ratelimit_reset="${1}"; shift
    local attempt="${1}"; shift

    local wait_seconds=0
    local regex_digits='^[[:digit:]]+$'
    local current_epoch
    local target_epoch

    if test -n "${retry_after}"; then
        if [[ "${retry_after}" =~ ${regex_digits} ]]; then
            wait_seconds="${retry_after}"
        else
            if target_epoch="$(date -d "${retry_after}" +%s 2>/dev/null)"; then
                if ! current_epoch="$(date +%s)"; then
                    return 1
                fi
                wait_seconds="$(( target_epoch - current_epoch ))"
            fi
        fi
    elif test "${ratelimit_remaining}" == '0'; then
        if [[ "${ratelimit_reset}" =~ ${regex_digits} ]]; then
            if ! current_epoch="$(date +%s)"; then
                return 1
            fi
            wait_seconds="$(( ratelimit_reset - current_epoch + 1 ))"
        fi
    fi

    if test "${wait_seconds}" -le 0; then
        if test -z "${retry_after}"; then
            if test "${ratelimit_remaining}" != '0'; then
                wait_seconds="$(( 60 * (2 ** attempt) ))"
            else
                wait_seconds=1
            fi
        else
            wait_seconds=1
        fi
    fi

    printf '%s\n' "${wait_seconds}"
}

invoke_curl_with_retry(){
    if test "${#}" -eq 0; then
        printf \
            'Error: No curl arguments were provided.\n' \
            1>&2
        return 1
    fi

    local temp_header_file
    local temp_stdout_file
    if ! temp_header_file="$(mktemp)"; then
        printf \
            'Error: Unable to create a temporary file for HTTP response headers.\n' \
            1>&2
        return 1
    fi
    if ! temp_stdout_file="$(mktemp)"; then
        rm -f "${temp_header_file}"
        printf \
            'Error: Unable to create a temporary file for HTTP response output.\n' \
            1>&2
        return 1
    fi

    local attempt=0
    local curl_exit_status
    local parsed_headers
    local http_status_code
    local retry_after
    local ratelimit_remaining
    local ratelimit_reset
    local is_rate_limited
    local wait_seconds

    while true; do
        curl_exit_status=0
        curl \
            --dump-header "${temp_header_file}" \
            "${@}" \
            > "${temp_stdout_file}" \
            || curl_exit_status="${?}"

        if test "${curl_exit_status}" -eq 0; then
            if test -s "${temp_stdout_file}"; then
                cat "${temp_stdout_file}"
            fi
            rm -f "${temp_header_file}" "${temp_stdout_file}"
            return 0
        fi

        if ! parsed_headers="$(parse_rate_limit_headers "${temp_header_file}")"; then
            if test -s "${temp_stdout_file}"; then
                cat "${temp_stdout_file}"
            fi
            rm -f "${temp_header_file}" "${temp_stdout_file}"
            return "${curl_exit_status}"
        fi

        IFS=$'\x1f' read -r \
            http_status_code \
            retry_after \
            ratelimit_remaining \
            ratelimit_reset \
            <<< "${parsed_headers}"

        is_rate_limited=false
        if test "${http_status_code}" == '429'; then
            is_rate_limited=true
        elif test "${http_status_code}" == '403'; then
            if test -n "${retry_after}"; then
                is_rate_limited=true
            elif test "${ratelimit_remaining}" == '0'; then
                is_rate_limited=true
            fi
        fi

        if test "${is_rate_limited}" == false; then
            if test -s "${temp_stdout_file}"; then
                cat "${temp_stdout_file}"
            fi
            rm -f "${temp_header_file}" "${temp_stdout_file}"
            return "${curl_exit_status}"
        fi

        if test "${attempt}" -ge "${RATE_LIMIT_MAX_RETRIES}"; then
            printf \
                'Error: Rate limit retry limit (%s) exceeded (HTTP %s).\n' \
                "${RATE_LIMIT_MAX_RETRIES}" \
                "${http_status_code}" \
                1>&2
            if test -s "${temp_stdout_file}"; then
                cat "${temp_stdout_file}"
            fi
            rm -f "${temp_header_file}" "${temp_stdout_file}"
            return "${curl_exit_status}"
        fi

        if ! wait_seconds="$(
            calculate_rate_limit_wait_seconds \
                "${retry_after}" \
                "${ratelimit_remaining}" \
                "${ratelimit_reset}" \
                "${attempt}"
            )"; then
            wait_seconds="$(( 60 * (2 ** attempt) ))"
        fi

        printf \
            'Warning: Rate limit encountered (HTTP %s). Waiting %s second(s) before retry (%s/%s)...\n' \
            "${http_status_code}" \
            "${wait_seconds}" \
            "$(( attempt + 1 ))" \
            "${RATE_LIMIT_MAX_RETRIES}" \
            1>&2

        sleep "${wait_seconds}"
        attempt="$(( attempt + 1 ))"
    done
}

printf \
    'Info: Checking the runtime parameters of the program...\n'
if test "${GITLAB_NAMESPACE}" == '**UNSET**'; then
    printf \
        'Error: The GITLAB_NAMESPACE environment variable must be set.\n' \
        1>&2
    exit 1
fi

regex_gitlab_pat='^glpat-'
while true; do
    printf \
        'Info: Please enter the GitLab personal access token: '
    if ! read -r gitlab_pat; then
        printf \
            '\nError: End of input encountered while reading the GitLab personal access token.\n' \
            1>&2
        exit 1
    fi

    if test -z "${gitlab_pat}"; then
        printf \
            'Error: The GitLab personal access token cannot be empty, please try again.\n' \
            1>&2
        continue
    fi

    if ! [[ "${gitlab_pat}" =~ ${regex_gitlab_pat} ]]; then
        printf \
            'Error: The specified value of the GitLab personal access token is invalid, it must start with "glpat-". Please try again.\n' \
            1>&2
        continue
    fi

    break
done

regex_github_pat='^github_pat_'
while true; do
    printf \
        'Info: Please enter the GitHub personal access token: '
    if ! read -r github_pat; then
        printf \
            '\nError: End of input encountered while reading the GitHub personal access token.\n' \
            1>&2
        exit 1
    fi

    if test -z "${github_pat}"; then
        printf \
            'Error: The GitHub personal access token cannot be empty, please try again.\n' \
            1>&2
        continue
    fi

    if ! [[ "${github_pat}" =~ ${regex_github_pat} ]]; then
        printf \
            'Error: The specified value of the GitHub personal access token is invalid, it must start with "github_pat_". Please try again.\n' \
            1>&2
        continue
    fi

    break
done

curl_opts_common=(
    --location

    --fail
    --silent
    --show-error
)
curl_opts_gitlab=(
    "${curl_opts_common[@]}"
    --header "PRIVATE-TOKEN: ${gitlab_pat}"
)

printf \
    'Info: Determining the type of the "%s" GitLab namespace...\n' \
    "${GITLAB_NAMESPACE}"
if ! namespace_raw="$(
    invoke_curl_with_retry \
        "${curl_opts_gitlab[@]}" \
        "${GITLAB_API_ENDPOINT}/namespaces/${GITLAB_NAMESPACE}"
    )"; then
    printf \
        'Error: Unable to query the namespace information of the "%s" GitLab namespace.\n' \
        "${GITLAB_NAMESPACE}" \
        1>&2
    exit 2
fi

jq_opts=(
    --raw-output
    --exit-status
)
if ! namespace_kind="$(jq "${jq_opts[@]}" .kind <<<"${namespace_raw}")"; then
    printf \
        'Error: Unable to parse out the namespace kind information of the "%s" GitLab namespace from the Namespaces GitLab API response.\n' \
        "${GITLAB_NAMESPACE}" \
        1>&2
    exit 2
fi

case "${namespace_kind}" in
    user)
        printf \
            'Info: The type of the "%s" GitLab namespace is a user.\n' \
            "${GITLAB_NAMESPACE}"
    ;;
    group)
        printf \
            'Info: The type of the "%s" GitLab namespace is a group.\n' \
            "${GITLAB_NAMESPACE}"
    ;;
    *)
        printf \
            'Error: Unable to determine the type of the "%s" GitLab namespace(namespace_kind == "%s").\n' \
            "${GITLAB_NAMESPACE}" \
            "${namespace_kind}" \
            1>&2
        exit 2
    ;;
esac

printf \
    'Info: Querying the list of projects in the "%s" GitLab namespace...' \
    "${GITLAB_NAMESPACE}"
projects=()

curl_opts_gitlab_pagination=(
    "${curl_opts_gitlab[@]}"

    # Write out the Link HTTP response header after the transfer
    --write-out '\n\n%header{link}'
)

case "${namespace_kind}" in
    user)
        for ((page = 1; ; page++)); do
            if test "${page}" -eq 1; then
                users_projects_url="${GITLAB_API_ENDPOINT}/users/${GITLAB_NAMESPACE}/projects?pagination=keyset&order_by=id&sort=asc&per_page=${PAGINATION_ENTRIES}"
            fi

            if ! namespace_projects_raw="$(
                invoke_curl_with_retry \
                    "${curl_opts_gitlab_pagination[@]}" \
                    "${users_projects_url}"
                )"; then
                printf \
                    'Error: Unable to query the list of projects in the "%s" GitLab namespace.\n' \
                    "${GITLAB_NAMESPACE}" \
                    1>&2
                exit 2
            fi

            sed_opts=(
                # Suppress default behavior of printing pattern space each sed cycle
                -n

                # Only print first line
                --expression='1p'
            )
            if ! namespace_projects_raw_response="$(
                sed "${sed_opts[@]}" <<<"${namespace_projects_raw}"
                )"; then
                printf \
                    'Error: Unable to parse out the Users API raw response from the curl output.\n' \
                    1>&2
                exit 2
            fi

            if ! namespace_projects_lines_raw="$(
                jq --raw-output '.[].path_with_namespace' \
                    <<<"${namespace_projects_raw_response}"
                )"; then
                printf \
                    '\nError: Unable to parse out the project paths of page "%s" of the list of projects in the "%s" GitLab namespace.\n' \
                    "${page}" \
                    "${GITLAB_NAMESPACE}" \
                    1>&2
                exit 2
            fi

            if test -n "${namespace_projects_lines_raw}"; then
                if ! mapfile -t namespace_projects_lines \
                    <<<"${namespace_projects_lines_raw}"; then
                    printf \
                        '\nError: Unable to load the projects lines to the namespace_projects_lines array.\n' \
                        1>&2
                    exit 2
                fi
                projects+=("${namespace_projects_lines[@]}")
            fi

            sed_opts=(
                # Suppress default behavior of printing pattern space each sed cycle
                -n

                # Only print third line
                --expression='3p'
            )
            if ! namespace_projects_raw_link="$(
                sed "${sed_opts[@]}" <<<"${namespace_projects_raw}"
                )"; then
                printf \
                    'Error: Unable to parse out the value of the Link header of the Users API response from the curl output.\n' \
                    1>&2
                exit 2
            fi

            if test -z "${namespace_projects_raw_link}"; then
                # No next page
                break
            fi

            grep_opts=(
                --perl-regexp
                --only-matching
                --regexp='[^<>]+(?=>; rel="next")'
            )
            if ! users_projects_url="$(
                grep "${grep_opts[@]}" <<<"${namespace_projects_raw_link}"
                )"; then
                printf \
                    'Error: Unable to parse out the URL of the next user projects page.\n' \
                    1>&2
                exit 2
            fi
            printf .
        done
        printf '\n'
    ;;
    group)
        # Groups API doesn't support keyset pagination for authenticated users yet, query page count first
        if ! namespace_projects_pages_raw="$(
                invoke_curl_with_retry \
                    --head \
                    "${curl_opts_gitlab[@]}" \
                    "${GITLAB_API_ENDPOINT}/groups/${GITLAB_NAMESPACE}/projects?per_page=${PAGINATION_ENTRIES}"
            )"; then
            printf \
                'Error: Unable to query the Groups API response header of the "%s" GitLab namespace.\n' \
                "${GITLAB_NAMESPACE}" \
                1>&2
            exit 2
        fi

        grep_opts=(
            --perl-regexp
            --regexp='(?<=^x-total-pages: )[[:digit:]]+'
            --ignore-case
            --only-matching
        )
        if ! namespace_projects_pages="$(grep "${grep_opts[@]}" <<< "${namespace_projects_pages_raw}")"; then
            printf \
                '\nWarning: Unable to query the pagination page count of the "%s" namespace projects.\n' \
                "${GITLAB_NAMESPACE}" \
                1>&2
            namespace_projects_pages=unknown
        fi

        # We should rely on the value of the Link HTTP response header
        # for the next page
        next_page_url="${GITLAB_API_ENDPOINT}/groups/${GITLAB_NAMESPACE}/projects?page=1&per_page=${PAGINATION_ENTRIES}"

        for ((page = 1; ; page++)); do
            # We need to clear this at the end of this loop iteration
            printf \
                -v progress_report \
                "(%s/%s)" \
                "${page}" \
                "${namespace_projects_pages}"
            printf '%s' "${progress_report}"

            if ! namespace_projects_raw="$(
                invoke_curl_with_retry \
                    "${curl_opts_gitlab_pagination[@]}" \
                    "${next_page_url}"
                )"; then
                printf \
                    '\nError: Unable to query page "%s" of the list of projects in the "%s" GitLab namespace.\n' \
                    "${page}" \
                    "${GITLAB_NAMESPACE}" \
                    1>&2
                exit 2
            fi

            sed_opts=(
                # Suppress default behavior of printing pattern space each sed cycle
                -n

                # Only print first line
                --expression='1p'
            )
            if ! namespace_projects_raw_response="$(
                sed "${sed_opts[@]}" <<<"${namespace_projects_raw}"
                )"; then
                printf \
                    '\nError: Unable to parse out the Groups API raw response from the curl output.\n' \
                    1>&2
                exit 2
            fi

            if ! namespace_projects_lines_raw="$(
                jq --raw-output '.[].path_with_namespace' \
                    <<<"${namespace_projects_raw_response}"
                )"; then
                printf \
                    '\nError: Unable to parse out the project paths of page "%s" of the list of projects in the "%s" GitLab namespace.\n' \
                    "${page}" \
                    "${GITLAB_NAMESPACE}" \
                    1>&2
                exit 2
            fi

            if test -z "${namespace_projects_lines_raw}"; then
                namespace_projects_lines=()
            else
                if ! mapfile -t namespace_projects_lines \
                    <<<"${namespace_projects_lines_raw}"; then
                    printf \
                        '\nError: Unable to load the projects lines to the namespace_projects_lines array.\n' \
                        1>&2
                    exit 2
                fi
            fi
            projects+=("${namespace_projects_lines[@]}")

            sed_opts=(
                # Suppress default behavior of printing pattern space each sed cycle
                -n

                # Only print third line
                --expression='3p'
            )
            if ! namespace_projects_raw_link="$(
                sed "${sed_opts[@]}" <<<"${namespace_projects_raw}"
                )"; then
                printf \
                    '\nError: Unable to parse out the Link HTTP response header from the curl output.\n' \
                    1>&2
                exit 2
            fi

            grep_opts=(
                --perl-regexp
                --only-matching
                --regexp='[^<>]+(?=>; rel="next")'
            )
            if ! next_page_url="$(
                grep "${grep_opts[@]}" <<<"${namespace_projects_raw_link}"
                )"; then
                # No next page
                break
            fi

            # Clear progress report string
            progress_report_chars="${#progress_report}"
            for ((char = 1; char <= progress_report_chars; char++ )); do
                printf '\b'
            done
        done
        printf '\n'
    ;;
    *)
        printf \
            'FATAL: Unsupported kind of namespace "%s".\n' \
            "${namespace_kind}" \
            1>&2
        exit 99
    ;;
esac

printf 'Info: Found the following %u GitLab projects:\n\n' "${#projects[@]}"

for project in "${projects[@]}"; do
    printf '* %s\n' "${project}"
done
printf '\n'

common_projects=()
skipped_repositories_file='skipped-repositories.txt'
declare -A skipped_repositories=()
if test -f "${skipped_repositories_file}"; then
    if ! test -r "${skipped_repositories_file}"; then
        printf \
            'Error: Unable to read the skipped repositories file "%s".\n' \
            "${skipped_repositories_file}" \
            1>&2
        exit 1
    fi
    printf \
        'Info: Loading the list of skipped repositories from "%s"...\n' \
        "${skipped_repositories_file}"
    # `|| test -n "${line}"` ensures that last line of the file is still
    # processed even if the last line is not newline-terminated.
    while IFS= read -r line || test -n "${line}"; do
        # Strips a trailing carriage return (`\r`), if present, so files
        # with Windows-style CRLF (`\r\n`) line endings are handled
        # properly.
        line="${line%$'\r'}"

        # Skip empty lines
        if test -z "${line}"; then
            continue
        fi

        skipped_repositories["${line}"]=1
    done < "${skipped_repositories_file}"
fi

curl_opts_github=(
    "${curl_opts_common[@]}"
    --header 'Accept: application/vnd.github+json'
    --header 'X-GitHub-Api-Version: 2022-11-28'
    --header "Authorization: Bearer ${github_pat}"
)
curl_opts_github_response_code_only=(
    "${curl_opts_github[@]}"
    --head
    --output /dev/null
    --write-out '%{http_code}'
)
for project in "${projects[@]}"; do
    if test -n "${skipped_repositories["${project}"]:-}"; then
        printf \
            'Info: Skipping the "%s" repository as it is listed in "%s"...\n' \
            "${project}" \
            "${skipped_repositories_file}"
        continue
    fi

    project_name="${project#*/}"

    if test "${project_name}" != "${project_name//\//}"; then
        printf \
            'Warning: Unsupported subgroup project "%s" detected, skipping...\n' \
            "${project}" \
            1>&2
        continue
    fi

    printf \
        'Info: Checking whether the "%s" project existed in the "%s" GitHub namespace...\n' \
        "${project_name}" \
        "${GITHUB_NAMESPACE}"
    if ! http_status_code="$(
        invoke_curl_with_retry "${curl_opts_github_response_code_only[@]}" \
            "${GITHUB_API_ENDPOINT}/repos/${GITHUB_NAMESPACE}/${project_name}" \
            2>/dev/null \
            || test "${?}" == 22 # Don't --fail on error HTTP status codes
        )"; then
        printf \
            'Error: Unable to get the repository information of the "%s" project exist in the "%s" GitHub namespace.\n' \
            "${project_name}" \
            "${GITHUB_NAMESPACE}" \
            1>&2
        exit 2
    fi

    case "${http_status_code}" in
        200)
            printf \
                'Info: Verified that the "%s" project exist in the "%s" GitHub namespace.\n' \
                "${project_name}" \
                "${GITHUB_NAMESPACE}"
            common_projects+=("${project}")
        ;;
        401)
            printf \
                'Error: The GitHub personal access token is invalid or has insufficient permissions.\n' \
                1>&2
            exit 2
        ;;
        404)
            printf \
                'Info: The "%s" project not found in the "%s" GitHub namespace, skipping...\n' \
                "${project_name}" \
                "${GITHUB_NAMESPACE}"
            continue
        ;;
        *)
            printf \
                'Error: Unable to get the repository information of the "%s" project exist in the "%s" GitHub namespace.\n' \
                "${project_name}" \
                "${GITHUB_NAMESPACE}" \
                1>&2
            exit 2
        ;;
    esac
done

printf \
    'Info: Found the following %u common projects:\n\n' \
    "${#common_projects[@]}"
for project in "${common_projects[@]}"; do
    printf '* %s\n' "${project}"
done
printf '\n'

printf \
    'Info: Rotating the push mirror credentials of the common projects...\n'
for project in "${common_projects[@]}"; do
    project_id_encoded="${project//\//%2F}"
    printf \
        'Info: Fetching the current push mirror settings of the "%s" project...\n' \
        "${project}"
    if ! project_push_mirrors_raw="$(
        invoke_curl_with_retry "${curl_opts_gitlab[@]}" \
            "${GITLAB_API_ENDPOINT}/projects/${project_id_encoded}/remote_mirrors"
        )"; then
        printf \
            'Error: Unable to query the push mirror settings of the "%s" project.\n' \
            "${project}" \
            1>&2
        exit 2
    fi

    exit_status=0
    project_github_push_mirrors_raw="$(
        jq "${jq_opts[@]}" \
            '[.[] | select(.url | startswith("https://") and contains("@github.com/"))]' \
            <<<"${project_push_mirrors_raw}"
    )" || exit_status="${?}"
    case "${exit_status}" in
        0|4)
            :
        ;;
        *)
            printf \
                'Error: Unable to parse out the information of GitHub push mirrors of the "%s" project from the Remote Mirrors GitLab API response.\n' \
                "${project}" \
                1>&2
            exit 2
        ;;
    esac

    exit_status=0
    project_github_push_mirror_ids_raw="$(
        jq "${jq_opts[@]}" \
            '.[] | .id' \
            <<<"${project_github_push_mirrors_raw}"
    )" || exit_status="${?}"
    case "${exit_status}" in
        0|4)
            :
        ;;
        *)
            printf \
                'Error: Unable to parse out the GitHub push mirror IDs of the "%s" project from the Remote Mirrors GitLab API response.\n' \
                "${project}" \
                1>&2
            exit 2
        ;;
    esac

    if test -z "${project_github_push_mirror_ids_raw}"; then
        printf \
            'Info: No GitHub push mirror settings found in the "%s" project.\n' \
            "${project}"
        project_github_push_mirror_ids=()
    else
        printf \
            'Info: Loading the GitHub push mirror IDs of the "%s" project into the project_github_push_mirror_ids array...\n' \
            "${project}"
        if ! mapfile -t project_github_push_mirror_ids \
            <<<"${project_github_push_mirror_ids_raw}"; then
            printf \
                'Error: Unable to load the GitHub push mirror IDs to the project_github_push_mirror_ids array.\n' \
                1>&2
            exit 2
        fi
    fi

    if test "${#project_github_push_mirror_ids[@]}" -gt 0; then
        for mirror_id in "${project_github_push_mirror_ids[@]}"; do
            exit_status=0
            mirror_url="$(
                jq "${jq_opts[@]}" \
                    --argjson mirror_id "${mirror_id}" \
                    '.[] | select(.id == $mirror_id) | .url' \
                    <<<"${project_github_push_mirrors_raw}"
            )" || exit_status="${?}"
            case "${exit_status}" in
                0)
                    :
                ;;
                *)
                    printf \
                        'Error: Unable to parse out the URL of the GitHub push mirror with the "%s" ID of the "%s" project from the Remote Mirrors GitLab API response.\n' \
                        "${mirror_id}" \
                        "${project}" \
                        1>&2
                    exit 2
            esac

            printf \
                'Info: Removing the GitHub push mirror setting "%s" (ID: "%s") of the "%s" project...\n' \
                "${mirror_url}" \
                "${mirror_id}" \
                "${project}"
            if ! invoke_curl_with_retry -X DELETE \
                "${curl_opts_gitlab[@]}" \
                "${GITLAB_API_ENDPOINT}/projects/${project_id_encoded}/remote_mirrors/${mirror_id}"; then
                printf \
                    'Error: Unable to remove the GitHub push mirror setting with the "%s" ID of the "%s" project.\n' \
                    "${mirror_id}" \
                    "${project}" \
                    1>&2
                exit 2
            fi
            printf \
                'Info: Successfully removed the GitHub push mirror setting with the "%s" ID of the "%s" project.\n' \
                "${mirror_id}" \
                "${project}"
        done
    fi

    printf \
        'Info: Constructing the payload for adding a new GitHub push mirror setting to the "%s" project...\n' \
        "${project}"
    mirror_url_with_token="https://${GITHUB_NAMESPACE}:${github_pat}@github.com/${GITHUB_NAMESPACE}/${project#*/}.git"
    jq_opts_payload_construction=(
        --null-input
        --arg url "${mirror_url_with_token}"
        --arg auth_method password
        --argjson enabled true
        --argjson keep_divergent_refs false
        --argjson only_protected_branches false
    )
    if ! payload="$(
        jq "${jq_opts_payload_construction[@]}" \
            '{
                url: $url,
                auth_method: $auth_method,
                enabled: $enabled,
                keep_divergent_refs: $keep_divergent_refs,
                only_protected_branches: $only_protected_branches
            }'
        )"; then
        printf \
            'Error: Unable to construct the payload for adding a new GitHub push mirror setting to the "%s" project.\n' \
            "${project}" \
            1>&2
        exit 2
    fi

    printf \
        'Info: Adding a new GitHub push mirror setting to the "%s" project...\n' \
        "${project}"
    if ! add_github_project_push_mirrors_raw="$(
        invoke_curl_with_retry "${curl_opts_gitlab[@]}" \
            --request POST \
            --header 'Content-Type: application/json' \
            --data-raw "${payload}" \
            "${GITLAB_API_ENDPOINT}/projects/${project_id_encoded}/remote_mirrors"
        )"; then
        printf \
            'Error: Unable to add the push mirror settings of the "%s" project.\n' \
            "${project}" \
            "${add_github_project_push_mirrors_raw}" \
            1>&2
        exit 2
    fi
done

printf \
    'Info: Operation completed without errors.\n'
