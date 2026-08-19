#!/usr/bin/env bash

set -o errexit
set -o nounset
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=compatibility.env
source "${EAC3_COMPAT_MANIFEST:-$SCRIPT_DIR/compatibility.env}"
# shellcheck source=lib/71-common.sh
source "$SCRIPT_DIR/lib/71-common.sh"

reload_audio=0
while (($#)); do
    case $1 in
        --reload-audio-stack) reload_audio=1 ;;
        -h|--help)
            printf '%s\n' 'usage: recover-7.1.sh [--reload-audio-stack]'
            exit 0
            ;;
        *) eac3_die "unknown DD+ 7.1 recovery option: $1" ;;
    esac
    shift
done

eac3_assert_test_overrides_safe
eac371_init_paths
eac371_lock_both
if [[ ! -e $EAC371_JOURNAL && ! -L $EAC371_JOURNAL ]]; then
    eac3_note 'no unfinished DD+ 7.1 transaction exists'
    exit 0
fi
eac371_parse_journal "$EAC371_JOURNAL"

if [[ $RELOAD_REQUESTED == 1 && $reload_audio -ne 1 ]]; then
    eac3_die 'interrupted transaction may have changed the running graph; recovery requires --reload-audio-stack'
fi

eac371_try_restore_journal_files ||
    eac3_die 'transaction files could not be restored exactly; journal was preserved'

case $TRANSACTION_TYPE in
    activate)
        if [[ -e $EAC371_STATE || -L $EAC371_STATE ]]; then
            [[ -f $EAC371_STATE && ! -L $EAC371_STATE ]] ||
                eac3_die 'activation state is not a regular file; journal was preserved'
            expected_activation=$ACTIVATION_DIR
            eac371_parse_active_state "$EAC371_STATE"
            [[ $ACTIVATION_DIR == "$expected_activation" ]] ||
                eac3_die 'activation state belongs to another transaction; journal was preserved'
            rm -f "$EAC371_STATE"
        fi
        ;;
    deactivate)
        expected_activation=$ACTIVATION_DIR
        if [[ -e $EAC371_STATE || -L $EAC371_STATE ]]; then
            [[ -f $EAC371_STATE && ! -L $EAC371_STATE ]] ||
                eac3_die 'active state is not a regular file; journal was preserved'
        elif [[ -f $DEACTIVATED_STATE && ! -L $DEACTIVATED_STATE ]]; then
            mv "$DEACTIVATED_STATE" "$EAC371_STATE"
        else
            eac3_die 'deactivation state could not be restored; journal was preserved'
        fi
        eac371_parse_active_state "$EAC371_STATE"
        [[ $ACTIVATION_DIR == "$expected_activation" ]] ||
            eac3_die 'restored active state belongs to another transaction; journal was preserved'
        ;;
esac

if [[ $RELOAD_REQUESTED == 1 ]]; then
    WIREPLUMBER_CONFIG=$WIREPLUMBER_DEST
    eac371_runtime_restart ||
        eac3_die 'audio stack recovery restart failed; journal was preserved'
    eac371_restore_runtime_choice \
        "$RUNTIME_PROFILE" "$RUNTIME_DEFAULT" "$RUNTIME_SINK" \
        "$RUNTIME_PROFILE_SET" ||
        eac3_die 'audio profile/default recovery failed; journal was preserved'
fi

eac371_clear_journal || eac3_die 'transaction recovered but journal could not be cleared'
eac3_note "recovered interrupted DD+ 7.1 $TRANSACTION_TYPE transaction"
