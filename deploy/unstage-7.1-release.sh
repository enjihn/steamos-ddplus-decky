#!/usr/bin/env bash
# Remove only the dormant DD+ 7.1 candidate pointer.  Releases are retained.

set -o errexit
set -o nounset
set -o pipefail

target_home=${EAC3_71_HOME:-${HOME:?HOME is not set}}
if [[ $target_home != /* || $target_home == / || \
      $target_home == *$'\n'* || $target_home == *$'\r'* || \
      $target_home == *\'* || $target_home == *\"* || \
      $target_home == *\\* ]]; then
    printf 'unsafe or broad target home: %s\n' "$target_home" >&2
    exit 1
fi
IFS=/ read -r -a home_components <<<"${target_home#/}"
for component in "${home_components[@]}"; do
    if [[ -z $component || $component == . || $component == .. ]]; then
        printf 'target home contains an unsafe path component: %s\n' \
            "$target_home" >&2
        exit 1
    fi
done
base="$target_home/.local/share/steamos-eac3-71"
candidate="$base/candidate"

if [[ -e $candidate && ! -L $candidate ]]; then
    printf 'candidate path is not a symlink; refusing to remove it: %s\n' "$candidate" >&2
    exit 1
fi
if [[ -L $candidate ]]; then
    target=$(readlink "$candidate")
    managed=0
    if [[ $target =~ ^releases/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        managed=1
    elif [[ $target == "$base/releases/"* ]]; then
        leaf=${target#"$base/releases/"}
        [[ $leaf =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && managed=1
    fi
    if ((managed == 0)); then
        printf 'candidate points outside the managed release tree: %s\n' "$target" >&2
        exit 1
    fi
    unlink "$candidate"
fi

printf 'DD+ 7.1 candidate unstaged; versioned releases were retained\n'
printf 'runtime configuration and audio services were not changed\n'
