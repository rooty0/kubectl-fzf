#!/usr/bin/env bash
# Differential PTY tests: foreign commands must behave the same with and
# without kubectl-fzf loaded. fzf owns Tab in both configurations.

set -u

scriptDir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin="${KFZF_TEST_ZSH_PLUGIN:-$scriptDir/../kubectl_fzf.plugin.zsh}"
expectedCompleter="${KFZF_TEST_EXPECTED_COMPLETER:-kubectl_fzf_completion}"
workDir="$(mktemp -d)"
socket="kfzf-foreign-$$"
session="foreign"
failures=0
testCount=0

trap 'tmux -L "$socket" kill-server 2>/dev/null; rm -rf "$workDir"' EXIT

mkdir -p "$workDir/files"
touch "$workDir/files/alpha.txt" "$workDir/files/beta.txt" "$workDir/files/gamma.txt"

cat >"$workDir/.zshrc" <<RC
fpath=($workDir/functions \$fpath)
autoload -Uz compinit && compinit -u -d '$workDir/zcompdump'
setopt auto_menu
if [[ \${KFZF_TEST_AUTO_MENU:-on} == off ]]; then
  unsetopt auto_menu
fi
zstyle ':completion:*:*:*:*:*' menu select
export FZF_DEFAULT_OPTS='--prompt=KFZFMARKER'
bindkey -e
# Distribution packages can predate fzf's --zsh output, and some return success
# without printing it.
if fzf_zsh="\$(fzf --zsh 2>/dev/null)" && [[ -n \$fzf_zsh ]]; then
  eval "\$fzf_zsh"
else
  source /usr/share/doc/fzf/examples/completion.zsh
  source /usr/share/doc/fzf/examples/key-bindings.zsh
fi
unset fzf_zsh
if [[ \${KFZF_TEST_NATIVE:-0} == 1 ]]; then
  source "\${KFZF_TEST_ZSH_PLUGIN:-$plugin}"
fi
bindkey '^I' >'$workDir/startup-binding'
print -r -- "\$_comps[kubectl]" >'$workDir/startup-completer'
print -r -- "\$+functions[__kubectl_fzf_native_complete]" >'$workDir/startup-helper'
alias ls=eza
__report_buffer() {
  print -r -- "\$BUFFER" >'$workDir/buffer'
}
zle -N __report_buffer
bindkey '^X^R' __report_buffer
PROMPT='KFZFREADY> '
RPROMPT=''
RC

fail()
{
    echo "FAIL $1"
    shift
    local detail
    for detail in "$@"; do
        echo "     $detail"
    done
    (( failures++ ))
}

start_shell()
{
    local native=$1 automenu=${2:-on}
    rm -f "$workDir/startup-binding" "$workDir/startup-completer" "$workDir/startup-helper"
    tmux -L "$socket" kill-session -t "$session" 2>/dev/null
    tmux -L "$socket" new-session -d -s "$session" -x 100 -y 30 -c "$workDir/files" \
        "env ZDOTDIR='$workDir' KFZF_TEST_NATIVE=$native KFZF_TEST_AUTO_MENU=$automenu zsh -d -i" \; \
        set-option -t "$session" remain-on-exit on
    local waited=0
    while (( waited < 300 )); do
        tmux -L "$socket" capture-pane -t "$session" -p 2>/dev/null | grep -q 'KFZFREADY>' && return 0
        sleep 0.05
        (( waited++ ))
    done
    echo "shell did not prompt" >&2
    tmux -L "$socket" display-message -p -t "$session" 'dead=#{pane_dead} status=#{pane_dead_status} command=#{pane_current_command}' >&2 || true
    tmux -L "$socket" capture-pane -e -p -t "$session" | tail -20 >&2 || true
    return 1
}

check_startup()
{
    local native=$1
    grep -q 'fzf-completion' "$workDir/startup-binding" || {
        echo "fzf did not own Tab: $(cat "$workDir/startup-binding")" >&2
        return 1
    }
    local helper
    helper=$(cat "$workDir/startup-helper" 2>/dev/null)
    if [[ "$native" == 0 ]]; then
        [[ "$helper" == 0 ]] || {
            echo "native helper unexpectedly loaded in the baseline" >&2
            return 1
        }
        return 0
    fi
    local completer
    completer=$(cat "$workDir/startup-completer" 2>/dev/null)
    if [[ "$completer" != "$expectedCompleter" || "$helper" != 1 ]]; then
        echo "unexpected native registration: completer='$completer' helper='$helper'" >&2
        return 1
    fi
}

run_tabs()
{
    local native=$1 input=$2 tabs=$3 automenu=${4:-on}
    start_shell "$native" "$automenu" || return 1
    check_startup "$native" || return 1
    rm -f "$workDir/buffer"
    tmux -L "$socket" send-keys -t "$session" -l -- "$input"
    local i
    for (( i = 0; i < tabs; i++ )); do
        tmux -L "$socket" send-keys -t "$session" Tab
        sleep 0.25
    done
    tmux -L "$socket" capture-pane -e -t "$session" -p >"$workDir/screen-$native"
    tmux -L "$socket" send-keys -t "$session" C-x C-r
    local waited=0
    while (( waited < 60 )) && [[ ! -s "$workDir/buffer" ]]; do
        sleep 0.05
        (( waited++ ))
    done
    [[ -s "$workDir/buffer" ]] || return 1
    cp "$workDir/buffer" "$workDir/buffer-$native"
}

check_differential()
{
    local description=$1 input=$2 tabs=$3 expected=${4-} automenu=${5:-on}
    (( testCount++ ))
    if ! run_tabs 0 "$input" "$tabs" "$automenu" || ! run_tabs 1 "$input" "$tabs" "$automenu"; then
        fail "$description" "the PTY harness did not report a buffer"
        return
    fi
    if [[ -n "$expected" ]] && { ! grep -q 'beta.txt' "$workDir/screen-0" || ! grep -q 'beta.txt' "$workDir/screen-1"; }; then
        fail "$description" "the candidate list was not visible in both configurations"
        return
    fi
    local baseline native
    baseline=$(cat "$workDir/buffer-0")
    native=$(cat "$workDir/buffer-1")
    if [[ "$baseline" != "$native" ]]; then
        fail "$description" "baseline: '$baseline'" "native:   '$native'"
    elif [[ -n "$expected" && "$native" != "$expected" ]]; then
        fail "$description" "expected: '$expected'" "got:      '$native'"
    else
        echo "ok   $description"
    fi
}

check_fzf_trigger()
{
    local input=$1
    (( testCount++ ))
    local native
    for native in 0 1; do
        start_shell "$native" || { fail "$input stays with fzf" "shell did not prompt"; return; }
        check_startup "$native" || { fail "$input stays with fzf" "startup validation failed"; return; }
        tmux -L "$socket" send-keys -t "$session" -l -- "$input"
        tmux -L "$socket" send-keys -t "$session" Tab
        sleep 0.8
        tmux -L "$socket" capture-pane -t "$session" -p >"$workDir/fzf-$native"
        if ! grep -q 'alpha.txt' "$workDir/fzf-$native" || ! grep -q 'KFZFMARKER' "$workDir/fzf-$native"; then
            fail "$input stays with fzf" "native=$native did not open the picker"
            return
        fi
    done
    echo "ok   $input stays with fzf"
}

check_differential "aliased ls lists on the first Tab" 'ls -la ' 1 'ls -la '
check_differential "aliased ls selects on the second Tab" 'ls -la ' 2 'ls -la alpha.txt '
check_differential "a foreign command after a pipe is untouched" 'cat f | ls -la ' 1 'cat f | ls -la '
check_differential "a foreign command after a pipe selects normally" 'cat f | ls -la ' 2 'cat f | ls -la alpha.txt '
check_differential "AUTO_MENU off remains off" 'ls -la ' 2 'ls -la ' off
check_fzf_trigger 'ls **'
check_fzf_trigger 'kubectl get pods **'

(( testCount++ ))
if ! KFZF_TEST_ZSH_PLUGIN=/dev/null start_shell 1; then
    fail "an empty native plugin fails startup validation" "the shell itself failed to start"
elif KFZF_TEST_ZSH_PLUGIN=/dev/null check_startup 1; then
    fail "an empty native plugin fails startup validation" "validation unexpectedly passed"
else
    echo "ok   an empty native plugin fails startup validation"
fi

printf '\n%d/%d passed\n' $((testCount - failures)) "$testCount"
exit $(( failures > 0 ))
