#!/usr/bin/env bash
#
###########################################################################
# 1Password helpers for direnv configuration.
#
# VERSION:
#    1.2.0+sylr.1
#
# HOMEPAGE:
#     https://github.com/tmatilai/direnv-1password
#
# INSTALL:
#     Copy this to `~/.config/direnv/lib/1password.sh` or download with
#     `source_url` command in the direnv configuration.
#     See the homepage for details.
#
# LICENCE:
#     MIT licence - Copyright (c) 2022-2026 Teemu Matilainen and contributors
#
###########################################################################

# Read environment variable values from 1Password.
from_op() {
    # Locals are prefixed so they cannot shadow the variables being exported.
    local _op_variables=()
    local _op_files=()
    local _op_options=()
    local _op_account=""
    local _op_account_set=0
    local _op_stdin=0
    local _op_overwrite=1
    local _op_verbose=0
    local _op_masking=1
    [[ ${GITHUB_ACTIONS:-} == "true" ]] || _op_masking=0
    local _op_name_regex='[A-Za-z_][A-Za-z0-9_]*'

    # `op` is the default. Where it is not installed, `opb`, the op-broker
    # client (https://github.com/sylr/op-broker), resolves references through
    # an `opbd` server on the tailnet instead.
    local _op_backend=op
    if ! has op; then
        if ! has opb; then
            log_error "1Password CLI 'op' not found, nor op-broker client 'opb'"
            return 1
        fi
        _op_backend=opb
    fi

    while [[ $# -gt 0 ]]; do
        case $1 in
            --no-overwrite)
                _op_overwrite=0
                shift
                ;;
            --verbose)
                _op_verbose=1
                shift
                ;;
            --no-gha-masking)
                _op_masking=0
                shift
                ;;
            --account)
                if [[ $# -lt 2 ]]; then
                    log_error "from_op: --account requires an argument"
                    return 1
                fi
                _op_options+=(--account "$2")
                _op_account="$2"
                _op_account_set=1
                shift 2
                ;;
            --*)
                log_error "from_op: Unknown option: $1"
                return 1
                ;;
            -)
                _op_stdin=1
                shift
                ;;
            *=*)
                _op_variables+=("$1")
                shift
                ;;
            *)
                _op_files+=("$1")
                watch_file "$1"
                shift
                ;;
        esac
    done

    # Read stdin only when no variable or file arguments are given, or with `-`.
    if [[ ${#_op_variables[@]} -eq 0 && ${#_op_files[@]} -eq 0 ]]; then
        _op_stdin=1
    fi
    if [[ $_op_stdin -ne 0 && -t 0 ]]; then
        log_error "from_op: No input nor arguments given"
        return 1
    fi

    # `${arr[@]+"${arr[@]}"}` expands empty arrays safely under `set -u` in
    # bash < 4.4.
    local _op_input _op_file
    _op_input="$(
        printf '%s\n' ${_op_variables[@]+"${_op_variables[@]}"}
        for _op_file in ${_op_files[@]+"${_op_files[@]}"}; do
            if [[ -r $_op_file ]]; then
                cat "$_op_file"
            else
                log_error "from_op: Cannot read file: $_op_file"
            fi
        done
        [[ $_op_stdin -eq 0 ]] || cat
    )"

    # Build the `op inject` template: one "NAME=reference" line per variable,
    # each followed by a marker line. Values may span multiple lines, so the
    # marker is what tells the output parser where a value ends.
    local _op_marker="# from_op end ${RANDOM}${RANDOM}"
    local _op_keys=()
    local _op_refs=()
    local _op_template=""
    local _opb_template=""
    local _op_line _op_key
    while IFS= read -r _op_line; do
        # Trim whitespace, skip blank lines and comments.
        _op_line="${_op_line#"${_op_line%%[![:space:]]*}"}"
        _op_line="${_op_line%"${_op_line##*[![:space:]]}"}"
        [[ -z $_op_line || $_op_line == \#* ]] && continue

        if [[ ! $_op_line =~ ^($_op_name_regex)= ]]; then
            log_error "from_op: Invalid variable definition: $_op_line"
            return 1
        fi
        _op_key="${BASH_REMATCH[1]}"

        # With --no-overwrite, skip variables that are set, even to an empty
        # value. `${var+x}` expands to `x` only if the variable is set.
        if [[ $_op_overwrite -eq 0 && -n ${!_op_key+x} ]]; then
            continue
        fi

        _op_keys+=("$_op_key")
        _op_refs+=("${_op_line#*=}")
        _op_template+="$_op_line"$'\n'"$_op_marker"$'\n'
        # `opb inject` only accepts references enclosed in `{{ }}`, and ends a
        # reference at the first `}}`: one inside the reference would make it
        # look up a truncated reference and append the rest to the value.
        if [[ $_op_backend == opb && ($_op_line == *"{{"* || $_op_line == *"}}"*) ]]; then
            log_error "from_op: References passed to 'opb' cannot contain '{{' or '}}': $_op_key"
            return 1
        fi
        _opb_template+="${_op_key}={{ ${_op_line#*=} }}"$'\n'"$_op_marker"$'\n'
    done <<<"$_op_input"

    if [[ ${#_op_keys[@]} -eq 0 ]]; then
        [[ $_op_verbose -eq 0 ]] || log_status "from_op: No variables to load from 1Password"
        return 0
    fi

    [[ $_op_verbose -eq 0 ]] || log_status "from_op: Loading variables from 1Password"

    # `op-cached` (https://github.com/sylr/op-cached) answers from the macOS
    # keychain in ~20ms. Every `op` invocation instead spends ~700ms on account
    # and usage-reporting requests, whether it resolves one reference or twenty,
    # so caching wins per variable even though `op-cached` takes only one
    # reference at a time. `op inject` stays the path when it is absent, and
    # DIRENV_1PASSWORD_NO_CACHE=1 forces it.
    local _op_injected _op_status=0
    if [[ $_op_backend == opb ]]; then
        # One `opb inject` resolves every reference in one request, and its
        # output has the same shape as `op inject`'s. `--account` needs opb
        # v0.2.0: older versions fail on the unknown flag rather than read the
        # broker's default account.
        _op_injected="$(printf '%s' "$_opb_template" | opb inject ${_op_options[@]+"${_op_options[@]}"})" || _op_status=$?
        case $_op_status in
            0) ;;
            2)
                log_error "from_op: op-broker denied access to a reference"
                return 1
                ;;
            3)
                log_error "from_op: 1Password is locked or the request was not approved on the op-broker server"
                return 1
                ;;
            4)
                if [[ -n $_op_account ]]; then
                    log_error "from_op: op-broker does not know the 1Password account '$_op_account'; use an account UUID or an alias configured on opbd"
                else
                    log_error "from_op: op-broker does not know the 1Password account; use an account UUID or an alias configured on opbd"
                fi
                return 1
                ;;
            *)
                # `--account ''` counts too: older opb rejects the flag itself.
                if [[ $_op_account_set -ne 0 ]]; then
                    log_error "from_op: 1Password injection through 'opb' failed; --account needs opb v0.2.0 or newer"
                else
                    log_error "from_op: 1Password injection through 'opb' failed"
                fi
                return 1
                ;;
        esac
    elif [[ ${DIRENV_1PASSWORD_NO_CACHE:-0} == 0 ]] && has op-cached; then
        local _op_idx _op_value
        _op_injected=""
        for ((_op_idx = 0; _op_idx < ${#_op_keys[@]}; _op_idx++)); do
            # `&& printf x` guards the trailing newline that command
            # substitution strips, and propagates failure: a trailing
            # `; printf x` would hide it behind printf's exit status.
            if ! _op_value="$(
                [[ -z $_op_account ]] || export OP_ACCOUNT="$_op_account"
                op-cached read "${_op_refs[_op_idx]}" && printf x
            )"; then
                log_error "from_op: 1Password lookup failed: ${_op_refs[_op_idx]}"
                return 1
            fi
            # `op read`, and so `op-cached read`, appends a newline that
            # `op inject` does not. Drop exactly one so both paths yield the
            # same bytes.
            _op_value="${_op_value%x}"
            _op_value="${_op_value%$'\n'}"
            _op_injected+="${_op_keys[_op_idx]}=${_op_value}"$'\n'"$_op_marker"$'\n'
        done
        # Command substitution strips trailing newlines from the `op inject`
        # output, and the parser below relies on that: the here-string adds one
        # back, so a kept newline would feed it a spurious empty line.
        _op_injected="${_op_injected%$'\n'}"
    elif ! _op_injected="$(printf '%s' "$_op_template" | op inject ${_op_options[@]+"${_op_options[@]}"})"; then
        log_error "from_op: 1Password injection failed"
        return 1
    fi

    # Export each "NAME=value" block. Never log the output: it is secret.
    local _op_i=0 _op_in_value=0 _op_value _op_masked
    while IFS= read -r _op_line; do
        if [[ $_op_line == "$_op_marker" ]]; then
            if [[ $_op_masking -ne 0 && -n $_op_value ]]; then
                # Mask secret values in GitHub Actions logs. Special characters
                # must be URL-encoded, `%` first.
                # See https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands#masking-a-value-in-a-log
                _op_masked="${_op_value//%/%25}"
                _op_masked="${_op_masked//$'\r'/%0D}"
                _op_masked="${_op_masked//$'\n'/%0A}"
                echo "::add-mask::${_op_masked}"
            fi
            export "${_op_keys[_op_i]}=$_op_value"
            _op_i=$((_op_i + 1))
            _op_in_value=0
        elif [[ $_op_in_value -ne 0 ]]; then
            _op_value+=$'\n'"$_op_line"
        elif [[ $_op_i -lt ${#_op_keys[@]} && $_op_line == "${_op_keys[_op_i]}="* ]]; then
            _op_value="${_op_line#*=}"
            _op_in_value=1
        else
            log_error "from_op: Unexpected output from 'op inject'"
            return 1
        fi
    done <<<"$_op_injected"

    if [[ $_op_i -ne ${#_op_keys[@]} ]]; then
        log_error "from_op: Unexpected output from 'op inject'"
        return 1
    fi
}
