# `op-cached` and `opb` are only visible to the script when a test opts in, and
# `op` only hides with STUB_NO_OP, so the rest of the suite keeps exercising the
# `op inject` path.
STUB_VALUE=""

has() {
    case $1 in
        op) [[ -z ${STUB_NO_OP:-} ]] ;;
        op-cached) [[ -n ${STUB_OP_CACHED:-} ]] ;;
        opb) [[ -n ${STUB_OPB:-} ]] ;;
        *) return 1 ;;
    esac
}

watch_file() {
    printf '%s\n' "$1" >>"${WATCH_FILE_LOG:?}"
}

log_error() {
    printf 'ERROR: %s\n' "$*" >&2
}

log_status() {
    printf 'STATUS: %s\n' "$*" >&2
}

direnv() {
    printf 'unexpected direnv invocation: %s\n' "$*" >&2
    return 1
}

dotenv_if_exists() {
    :
}

# Mimics `op inject`: replaces secret references, passes all other text
# through verbatim.
op() {
    if [[ $1 != inject ]]; then
        printf 'unexpected op invocation: %s\n' "$*" >&2
        return 1
    fi

    shift
    printf '%s\n' "$*" >>"${OP_ARGS_LOG:?}"

    local line reference value
    while IFS= read -r line; do
        while [[ $line =~ op://[^[:space:]]+ ]]; do
            reference=${BASH_REMATCH[0]}
            stub_secret_value "$reference" || return 1
            value=$STUB_VALUE
            line=${line/"$reference"/$value}
        done
        printf '%s\n' "$line"
    done
}

# The secret values both stubs resolve, returned in STUB_VALUE rather than on
# stdout: command substitution strips trailing newlines, and several of these
# values carry one deliberately.
stub_secret_value() {
    local value
    case $1 in
        op://vault/item/field) value=single-secret ;;
        op://vault/first/field) value=first-secret ;;
        op://vault/other/field) value=other-secret ;;
        op://vault/file/field) value=file-secret ;;
        op://vault/dollar/field) value=pa\$\$word\$with\$dollars ;;
        op://vault/quotes/field) value=$'it\'s "quoted" \\back\\slash `cmd`' ;;
        op://vault/empty/field) value= ;;
        op://vault/spaces/field) value=$' \tpadded secret \t' ;;
        op://vault/percent/field) value=$'100%\r\n' ;;
        op://vault/multiline/field) value=$'-----BEGIN KEY-----\nline1\n\nOTHER_SECRET=not-a-var\n-----END KEY-----\n' ;;
        op://vault/missing/field) return 1 ;;
        *) value="value-for-${1}" ;;
    esac
    STUB_VALUE=$value
}

# Mimics `op-cached read`: one reference at a time, and like `op read` it
# appends a newline to whatever the field holds.
op-cached() {
    if [[ $1 != read ]]; then
        printf 'unexpected op-cached invocation: %s\n' "$*" >&2
        return 1
    fi

    shift
    printf '%s\n' "${OP_ACCOUNT:-<no-account>} $*" >>"${OP_CACHED_ARGS_LOG:?}"

    stub_secret_value "$1" || return 1
    printf '%s\n' "$STUB_VALUE"
}

# Mimics `opb inject`: replaces `{{ op://... }}` references and passes all
# other text through verbatim, but rejects bare references like the real one.
# Like the real one, a reference ends at the first `}}`, may contain spaces,
# and expands `$VAR` and `${VAR}`.
# Exits 2, as for access denied, on op://vault/denied/field, and 3, as for a
# locked 1Password, on op://vault/locked/field. Takes `--account` like opb
# v0.2.0, the last one winning, and exits 4 for the account "unknown"; with
# STUB_OPB_NO_ACCOUNT it rejects the flag like v0.1.1.
opb() {
    if [[ $1 != inject ]]; then
        printf 'unexpected opb invocation: %s\n' "$*" >&2
        return 1
    fi

    shift
    printf '%s\n' "$*" >>"${OPB_ARGS_LOG:?}"

    local account="" account_set=0
    while [[ $# -gt 0 ]]; do
        case $1 in
            --account)
                account=$2 account_set=1
                shift 2
                ;;
            *) shift ;;
        esac
    done
    if [[ $account_set -ne 0 ]]; then
        if [[ -n ${STUB_OPB_NO_ACCOUNT:-} ]]; then
            printf 'Error: unknown flag: --account\n' >&2
            return 1
        fi
        [[ $account != unknown ]] || return 4
    fi

    # The template holds only references and from_op's own text, which has no
    # `$`, so expanding variables in the whole line is the same as in the
    # references alone.
    local braced_var='\$\{([A-Za-z_][A-Za-z0-9_]*)\}'
    # shellcheck disable=SC2016 # a regex, not an expansion
    local bare_var='\$([A-Za-z_][A-Za-z0-9_]*)'
    local regex='\{\{ (op://[^}]*[^}[:space:]]) *\}\}'
    local line rest match reference name
    while IFS= read -r line; do
        while [[ $line =~ $braced_var || $line =~ $bare_var ]]; do
            name=${BASH_REMATCH[1]}
            line=${line/"${BASH_REMATCH[0]}"/${!name-}}
        done
        rest=$line
        while [[ $rest =~ $regex ]]; do
            match=${BASH_REMATCH[0]}
            reference=${BASH_REMATCH[1]}
            rest=${rest/"$match"/}
            [[ $reference != op://vault/denied/field ]] || return 2
            [[ $reference != op://vault/locked/field ]] || return 3
            stub_secret_value "$reference" || return 1
            line=${line/"$match"/$STUB_VALUE}
        done
        if [[ $rest == *op://* ]]; then
            printf 'opb: bare secret reference; enclose it in {{ }}\n' >&2
            return 1
        fi
        printf '%s\n' "$line"
    done
}
