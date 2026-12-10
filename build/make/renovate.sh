#!/usr/bin/env bash
set -o errexit
set -o nounset
set -o pipefail

# Updates <PREFIX>_CHECKSUM (sha256) in Dockerfiles for every <PREFIX>_URL whose resolved value changed compared to HEAD.
# An optional <PREFIX>_CHECKSUM_URL points to an upstream checksum file that the download has to match.
# Variables are read from the NAME=value pairs of ENV/ARG instructions and expanded in file order, like Docker does.

usage() {
    echo "Usage: $0 update-dockerfile-checksums <file>..." >&2
    exit 2
}

# Prints "NAME=value" for every NAME=value pair of the ENV/ARG instructions on stdin, with quotes removed,
# an empty line after each instruction and "--FROM" for each FROM instruction.
# Handles several pairs per line and instructions continued with a trailing backslash.
# Skips ARG without a default and the legacy "ENV NAME value" form.
read_vars() {
    awk '
        function emit(instruction,    i, c, quote, token, tokens, n) {
            if (instruction ~ /^[ \t]*[Ff][Rr][Oo][Mm][ \t]/) { print "--FROM"; return }
            if (instruction !~ /^[ \t]*([Ee][Nn][Vv]|[Aa][Rr][Gg])[ \t]/) return
            sub(/^[ \t]*[A-Za-z]+[ \t]+/, "", instruction)
            n = 0; token = ""; quote = ""
            for (i = 1; i <= length(instruction); i++) {
                c = substr(instruction, i, 1)
                if (quote == "" && c == "\\" && i < length(instruction)) { token = token substr(instruction, ++i, 1); continue }
                if (quote == "\"" && c == "\\" && substr(instruction, i + 1, 1) ~ /["\\]/) { token = token substr(instruction, ++i, 1); continue }
                if (quote != "" && c == quote) { quote = ""; continue }
                if (quote == "" && (c == "\"" || c == "\047")) { quote = c; continue }
                if (quote == "" && (c == " " || c == "\t")) { if (token != "") tokens[++n] = token; token = ""; continue }
                token = token c
            }
            if (token != "") tokens[++n] = token
            if (n > 0 && tokens[1] !~ /=/) return
            for (i = 1; i <= n; i++)
                if (tokens[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) print tokens[i]
            print ""
        }
        # Comment and empty lines neither start nor end an instruction.
        /^[ \t]*(#.*)?$/ { next }
        {
            line = $0
            if (line ~ /\\[ \t]*$/) { sub(/\\[ \t]*$/, "", line); pending = pending line " "; next }
            emit(pending line); pending = ""
        }
        END { if (pending != "") emit(pending) }
    '
}

# Sets the value of variable $1 to $2 in the ENV/ARG instructions of file $3, keeping quotes around the old value.
write_var() {
    awk -v name="$1" -v value="$2" '
        function replace(line,    start, rest, q, end) {
            if (!match(line, "(^|[ \t])" name "=")) return line
            start = RSTART + RLENGTH - 1
            rest = substr(line, start + 1)
            q = substr(rest, 1, 1)
            if (q == "\"" || q == "\047") end = index(substr(rest, 2), q) + 1
            else { match(rest, /^[^ \t\\]*/); end = RLENGTH; q = "" }
            return substr(line, 1, start) q value q substr(rest, end + 1)
        }
        # Comment and empty lines neither start nor end an instruction.
        /^[ \t]*(#.*)?$/ { print; next }
        {
            if (!continued) in_vars = /^[ \t]*([Ee][Nn][Vv]|[Aa][Rr][Gg])[ \t]/
            if (in_vars) $0 = replace($0)
            continued = /\\[ \t]*$/
            print
        }
    ' "$3"
}

# Expands ${NAME} references in $2 with the values of the associative array named $1.
# Unknown references stay as they are.
expand() {
    local -n known="$1"
    local value="$2"
    local result=""
    local name
    while true; do
        # shellcheck disable=SC2016 # matches a literal ${...}
        case "${value}" in
            *'${'*'}'*) ;;
            *) break ;;
        esac
        result+="${value%%\$\{*}"
        value="${value#*\$\{}"
        name="${value%%\}*}"
        value="${value#*\}}"
        if test -n "${known[${name}]+set}"; then
            result+="${known[${name}]}"
        else
            result+="\${${name}}"
        fi
    done
    printf '%s' "${result}${value}"
}

# Fills the associative array named $1 with the expanded variables of all stages read from stdin.
# ${...} only resolves variables from earlier instructions of the same stage, not from the same instruction:
# "ENV A=1 B=${A}" leaves ${A} unresolved, like Docker does.
# Every FROM starts with no variables. Docker would inherit them for "FROM <stage>" and global ARGs, this does not.
load_vars() {
    local -n target="$1"
    local -A stage=() instruction=()
    local name value
    while IFS='=' read -r name value; do
        case "${name}" in
            --FROM)
                stage=()
                ;;
            "")
                # shellcheck disable=SC2034 # expand reads stage by name, target is a nameref
                for name in "${!instruction[@]}"; do
                    stage["${name}"]="${instruction[${name}]}"
                    target["${name}"]="${instruction[${name}]}"
                done
                instruction=()
                ;;
            *)
                instruction["${name}"]="$(expand stage "${value}")"
                ;;
        esac
    done < <(read_vars)
}

# Fails if value $3 of variable $2 in file $1 still contains a $ after expansion.
fail_if_unresolved() {
    case "$3" in
        *'$'*)
            echo "Error: $1: $2 has unresolved variables: $3" >&2
            exit 1
            ;;
    esac
}

# Downloads URL $2 (referenced in file $1) to $3. HTTP errors and non-HTTPS URLs or redirects fail.
download() {
    echo "$1: downloading $2" >&2
    curl --fail --silent --show-error --location --retry 3 \
        --proto '=https' --proto-redir '=https' \
        --output "$3" "$2"
}

# Prints the lowercase sha256 for file name $2 from checksum file $1, in bare-hash, sha256sum ("hash  name")
# or BSD ("SHA256 (name) = hash") format. Lines of other algorithms are skipped.
# A file with exactly one hash also matches another file name: the caller compares it with the download anyway.
# Prints nothing if no hash fits.
upstream_checksum() {
    awk -v name="$2" '
        {
            sub(/\r$/, "")
            entry = $0
            if ($0 ~ /^SHA256 \(.*\) = /) {
                hash = $NF
                sub(/^SHA256 \(/, "", entry)
                sub(/\) = [^ ]*$/, "", entry)
            } else {
                hash = $1
                sub(/^[ \t]*[^ \t]+[ \t]*/, "", entry)
                sub(/^\*/, "", entry)
            }
        }
        length(hash) != 64 || hash !~ /^[0-9A-Fa-f]+$/ { next }
        {
            hashes++
            hash = tolower(hash)
            sub(/.*\//, "", entry)
            if (entry == name) { print hash; found = 1; exit }
            only = hash
        }
        END { if (!found && hashes == 1) print only }
    ' "$1"
}

update_checksums() {
    test "$#" -gt 0 || usage
    git rev-parse --verify --quiet HEAD > /dev/null || {
        echo "Error: not inside a git repository with at least one commit" >&2
        exit 1
    }

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    # shellcheck disable=SC2064 # expand tmp_dir now, it is local
    trap "rm -rf '${tmp_dir}'" EXIT

    # Compute every checksum before touching any file, so a failed download leaves all files unchanged.
    local updates=()
    local file name prefix url checksum_url checksum download_name upstream
    for file in "$@"; do
        local -A current=() previous=()
        load_vars current < "${file}"
        load_vars previous < <(git show "HEAD:./${file}" 2> /dev/null || true)

        while IFS='=' read -r name _; do
            prefix="${name%_CHECKSUM}"
            test -n "${current[${prefix}_URL]+set}" || {
                echo "Error: ${file}: ${name} has no ${prefix}_URL" >&2
                exit 1
            }
            url="${current[${prefix}_URL]}"
            checksum_url="${current[${prefix}_CHECKSUM_URL]-}"
            fail_if_unresolved "${file}" "${prefix}_URL" "${url}"
            fail_if_unresolved "${file}" "${prefix}_CHECKSUM_URL" "${checksum_url}"

            if test "${url}" = "${previous[${prefix}_URL]-}" \
                && test "${checksum_url}" = "${previous[${prefix}_CHECKSUM_URL]-}" \
                && test -n "${previous[${name}]+set}"; then
                echo "${file}: ${name} unchanged" >&2
                continue
            fi

            download "${file}" "${url}" "${tmp_dir}/download"
            checksum="$(sha256sum < "${tmp_dir}/download" | cut -d' ' -f1)"

            if test -n "${checksum_url}"; then
                download "${file}" "${checksum_url}" "${tmp_dir}/checksums"
                download_name="${url##*/}"
                download_name="${download_name%%[?#]*}"
                upstream="$(upstream_checksum "${tmp_dir}/checksums" "${download_name}")"
                test -n "${upstream}" || {
                    echo "Error: ${file}: ${checksum_url} has no sha256 for ${download_name}" >&2
                    exit 1
                }
                test "${upstream}" = "${checksum}" || {
                    echo "Error: ${file}: ${url} has sha256 ${checksum}, but ${checksum_url} says ${upstream}" >&2
                    exit 1
                }
            fi

            updates+=("${file}" "${name}" "${checksum}")
        done < <(read_vars < "${file}" | grep -E '^[A-Za-z0-9_]+_CHECKSUM=' || true)
        unset current previous
    done

    local i
    for ((i = 0; i < ${#updates[@]}; i += 3)); do
        file="${updates[i]}"
        name="${updates[i + 1]}"
        checksum="${updates[i + 2]}"
        write_var "${name}" "${checksum}" "${file}" > "${tmp_dir}/rewritten"
        cat "${tmp_dir}/rewritten" > "${file}"
        echo "${file}: ${name} updated to ${checksum}" >&2
    done
}

case "${1-}" in
    update-dockerfile-checksums)
        shift
        update_checksums "$@"
        ;;
    *) usage ;;
esac
