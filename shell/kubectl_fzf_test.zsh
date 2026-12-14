#!/usr/bin/env zsh
# Drives native completion inside a real interactive zsh (through zpty) and
# checks what it leaves on the command line. The completion binary is replaced by
# a stub so the cases stay hermetic: no cluster, no cache, no fzf.
#
# Usage: zsh shell/kubectl_fzf_test.zsh

set -u
unset KUBECTL_FZF_COMPLETION_BIN
zmodload zsh/zpty

typeset -g pluginDir="${0:A:h}"
typeset -g workDir
typeset -gi failures=0 testCount=0

workDir=$(mktemp -d)
trap 'zpty -d kfzf 2>/dev/null; rm -rf "$workDir"' EXIT

# The stub records how it was called and answers with a canned response, so each
# case can drive the plugin down a chosen path.
cat >"$workDir/stub" <<'STUB'
#!/usr/bin/env zsh
# One argument per line, bracketed, so an argument holding a space is told apart
# from two arguments and a trailing empty one is not lost.
{ for arg in "$@"; do print -r -- "[$arg]"; done } >"$STUB_ARGS_FILE"
local -i callNumber=1
[[ -f "$STUB_CALLS_FILE" ]] && callNumber=$(( $(wc -l <"$STUB_CALLS_FILE") + 1 ))
print -r -- called >>"$STUB_CALLS_FILE"
local responseFile="$STUB_RESPONSE_FILE" exitFile="$STUB_EXIT_FILE"
[[ -f "$responseFile.$callNumber" ]] && responseFile="$responseFile.$callNumber"
[[ -f "$exitFile.$callNumber" ]] && exitFile="$exitFile.$callNumber"
if [[ -s "$exitFile" ]]; then
  exit "$(<"$exitFile")"
fi
cat "$responseFile"
STUB
chmod +x "$workDir/stub"

# Completion falls back to the stock zsh completion in several cases. Running
# from an empty directory keeps that from inserting filenames of its own.
mkdir -p "$workDir/empty" "$workDir/zdotdir"

cat >"$workDir/zdotdir/.zshrc" <<RC
# The harness waits for this prompt: typing before zle has drawn it loses input.
PS1='KFZFREADY>' PS2='' RPS1=''
export STUB_ARGS_FILE='$workDir/args'
export STUB_RESPONSE_FILE='$workDir/response'
export STUB_EXIT_FILE='$workDir/exit'
export STUB_CALLS_FILE='$workDir/calls'
KUBECTL_FZF_COMPLETION_BIN=\${KUBECTL_FZF_COMPLETION_BIN:-$workDir/stub}
cd '$workDir/empty'
autoload -Uz compinit && compinit -u -d '$workDir/zcompdump'
if [[ -n "\${KFZF_MATCHER_TEST:-}" ]]; then
  zstyle ':completion:*' matcher-list 'm:{[:lower:][:upper:]}={[:upper:][:lower:]}' 'r:|=*' 'l:|=* r:|=*'
fi
# zsh picks vi bindings when EDITOR names vi, and there ^B inserts itself rather
# than moving the cursor. The keymap is pinned so the cases read the same on any
# machine, and it is done before the bindings below, as -e resets them.
bindkey -e
bindkey '^I' expand-or-complete
alias k=kubectl
alias kg='kubectl get'
source '$pluginDir/kubectl_fzf.plugin.zsh'
# Native completion delegates declined requests to _kubectl directly. Replace
# it with a deterministic completer so fallback tests never depend on the host.
_kubectl() {
  compdef _kubectl kubectl
  print -r -- called >>'$workDir/fallback-calls'
  print -r -- "\$#" >'$workDir/fallback-args'
  if [[ -n "\${KFZF_MARKER_FALLBACK:-}" ]]; then
    print -r -- called >'$workDir/fallback'
  fi
  return \${KFZF_FALLBACK_STATUS:-0}
}
if [[ -n "\${KFZF_NO_KUBECTL:-}" ]]; then
  unfunction _kubectl
  _default() {
    print -r -- "\$#" >'$workDir/default-args'
    _files
  }
fi
# Reports the line the widget produced, and where it left the cursor, so the
# checks never have to parse what the terminal painted.
__report_buffer() {
  print -r -- "<<<\$BUFFER>>>" >'$workDir/buffer'
  print -r -- "\$CURSOR" >'$workDir/cursor'
  print -r -- "\$_comps[kubectl]" >'$workDir/comps-kubectl'
}
zle -N __report_buffer
bindkey '^X^R' __report_buffer
RC

export ZDOTDIR="$workDir/zdotdir"
# zle stays out of the way when the terminal is unknown, and the pty inherits
# whatever the caller had.
export TERM=${TERM:-xterm-256color}

# Consumes pty output until the pattern shows up.
wait_for()
{
  local pattern="$1" seen="" chunk
  local -i waited=0
  while (( waited < 200 )); do
    if zpty -r -t kfzf chunk 2>/dev/null; then
      seen+="$chunk"
      [[ "$seen" == *${~pattern}* ]] && return 0
    else
      sleep 0.05
      (( waited++ ))
    fi
  done
  return 1
}

# press_tab <buffer> [reportNeeded] [leftMoves]: types the buffer, walks the
# cursor back over leftMoves characters, presses Tab and prints the resulting
# line. Cases that only look at how the binary was called pass a 0 for
# reportNeeded, as the stock completion may open a listing that eats the
# reporting key.
press_tab()
{
  local buffer="$1" out key=${5:-$'\t'}
  local -i reportNeeded=${2:-1} leftMoves=${3:-0} tabCount=${4:-1} waited=0

  rm -f "$workDir/buffer" "$workDir/args" "$workDir/cursor" "$workDir/calls" \
    "$workDir/fallback-calls" "$workDir/fallback-args" "$workDir/default-args"
  zpty -d kfzf 2>/dev/null
  # -d skips the global rc files: only the harness zshrc should shape the shell.
  zpty kfzf zsh -d -i
  if ! wait_for 'KFZFREADY>'; then
    print -r -- "harness: the interactive shell never prompted"
    return 1
  fi

  zpty -w -n kfzf "$buffer"
  sleep 0.3
  # ^B is backward-char, which the pty carries more reliably than an arrow key.
  if (( leftMoves )); then
    repeat leftMoves; do zpty -w -n kfzf $'\C-B'; done
    sleep 0.3
  fi
  repeat tabCount; do
    zpty -w -n kfzf "$key"
    sleep 0.4
  done
  sleep 0.6
  zpty -w -n kfzf $'\C-X\C-R'
  while (( waited < 60 )) && [[ ! -s "$workDir/buffer" ]]; do
    sleep 0.05
    (( waited++ ))
  done
  zpty -d kfzf 2>/dev/null

  if [[ ! -s "$workDir/buffer" ]]; then
    (( reportNeeded )) || return 0
    print -r -- "harness: the widget never reported a line"
    return 1
  fi
  out=$(<"$workDir/buffer")
  out=${out##*<<<}
  out=${out%%>>>*}
  print -r -- "$out"
}

fail()
{
  print -r -- "FAIL $1"
  shift
  local detail
  for detail in "$@"; do
    print -r -- "     $detail"
  done
  (( failures++ ))
}

# check_line <description> <buffer> <expected line>
check_line()
{
  local description="$1" buffer="$2" expected="$3" got
  (( testCount++ ))
  got=$(press_tab "$buffer") || { fail "$description" "$got"; return; }
  if [[ "$got" == "$expected" ]]; then
    print -r -- "ok   $description"
  else
    fail "$description" "buffer:   '$buffer'" "expected: '$expected'" "got:      '$got'"
  fi
}

# check_line_at <description> <left of cursor> <right of cursor> <expected left>
# <expected right>: the same, with the cursor left of the end of the line. Where
# the cursor is left afterwards is checked too, since a completion that lands the
# cursor in the wrong place is as bad as one that writes the wrong line.
check_line_at()
{
  local description="$1" left="$2" right="$3" wantLeft="$4" wantRight="$5" got
  local -i gotCursor
  (( testCount++ ))
  got=$(press_tab "$left$right" 1 ${#right}) || { fail "$description" "$got"; return; }
  gotCursor=$(<"$workDir/cursor")
  if [[ "$got" == "$wantLeft$wantRight" ]] && (( gotCursor == ${#wantLeft} )); then
    print -r -- "ok   $description"
  else
    fail "$description" "typed:    '$left<cursor>$right'" \
      "expected: '$wantLeft<cursor>$wantRight'" \
      "got:      '${got[1,gotCursor]}<cursor>${got[gotCursor+1,-1]}'"
  fi
}

# check_args_at <description> <left of cursor> <right of cursor> <expected argv>
check_args_at()
{
  local description="$1" left="$2" right="$3" expected="$4" got
  local -a gotArgs
  (( testCount++ ))
  press_tab "$left$right" 0 ${#right} >/dev/null || { fail "$description" "harness failure"; return; }
  if [[ ! -e "$workDir/args" ]]; then
    fail "$description" "line: '$left<cursor>$right'" "the completion binary was never called"
    return
  fi
  gotArgs=("${(@f)$(<"$workDir/args")}")
  got="${(pj: :)gotArgs}"
  if [[ "$got" == "$expected" ]]; then
    print -r -- "ok   $description"
  else
    fail "$description" "expected argv: '$expected'" "got argv:      '$got'"
  fi
}

# check_not_called <description> <buffer>: the completion binary must not be
# reached at all, the line belongs to something other than kubectl.
check_not_called()
{
  local description="$1" buffer="$2" got
  (( testCount++ ))
  got=$(press_tab "$buffer" 0) || { fail "$description" "$got"; return; }
  if [[ -e "$workDir/args" ]]; then
    fail "$description" "buffer: '$buffer'" \
      "the completion binary was called with: '$(<"$workDir/args")'"
  else
    print -r -- "ok   $description"
  fi
}

# check_args <description> <buffer> <expected argv>
check_args()
{
  local description="$1" buffer="$2" expected="$3" got
  local -a gotArgs
  (( testCount++ ))
  # The reported line is of no interest here, and a case that ends in a fallback
  # may open a listing that eats the reporting key.
  press_tab "$buffer" 0 >/dev/null || { fail "$description" "harness failure"; return; }
  if [[ ! -e "$workDir/args" ]]; then
    fail "$description" "buffer: '$buffer'" "the completion binary was never called"
    return
  fi
  gotArgs=("${(@f)$(<"$workDir/args")}")
  got="${(pj: :)gotArgs}"
  if [[ "$got" == "$expected" ]]; then
    print -r -- "ok   $description"
  else
    fail "$description" "expected argv: '$expected'" "got argv:      '$got'"
  fi
}

# check_fallback <description> <buffer>: the binary declined the position, so
# native completion delegates to _kubectl with the line exactly as typed.
check_fallback()
{
  local description="$1" buffer="$2" got
  local -i harnessRc
  (( testCount++ ))
  rm -f "$workDir/fallback"
  export KFZF_MARKER_FALLBACK=1
  got=$(press_tab "$buffer")
  harnessRc=$?
  unset KFZF_MARKER_FALLBACK
  if (( harnessRc )); then
    fail "$description" "$got"
    return
  fi
  if [[ ! -e "$workDir/fallback" ]]; then
    fail "$description" "buffer: '$buffer'" \
      "native completion never reached _kubectl"
    return
  fi
  if [[ "$got" != "$buffer" ]]; then
    fail "$description" "the line was altered on the way to the fallback" \
      "expected: '$buffer'" "got:      '$got'"
    return
  fi
  print -r -- "ok   $description"
}

check_fallback_at()
{
  local description="$1" left="$2" right="$3" got
  local -i harnessRc gotCursor
  (( testCount++ ))
  rm -f "$workDir/fallback"
  export KFZF_MARKER_FALLBACK=1
  got=$(press_tab "$left$right" 1 ${#right})
  harnessRc=$?
  unset KFZF_MARKER_FALLBACK
  if (( harnessRc )); then
    fail "$description" "$got"
    return
  fi
  gotCursor=$(<"$workDir/cursor")
  if [[ ! -e "$workDir/fallback" ]]; then
    fail "$description" "native completion never reached _kubectl"
  elif [[ "$got" != "$left$right" ]] || (( gotCursor != ${#left} )); then
    fail "$description" "the line or cursor changed on fallback" \
      "expected: '$left<cursor>$right'" \
      "got:      '${got[1,gotCursor]}<cursor>${got[gotCursor+1,-1]}'"
  else
    print -r -- "ok   $description"
  fi
}

check_invocations()
{
  local description="$1" buffer="$2" expectedBuffer="$3"
  local -i expectedBinary=$4 expectedFallback=$5 binaryCalls=0 fallbackCalls=0
  (( testCount++ ))
  [[ -f "$workDir/calls" ]] && binaryCalls=$(wc -l <"$workDir/calls")
  [[ -f "$workDir/fallback-calls" ]] && fallbackCalls=$(wc -l <"$workDir/fallback-calls")
  if (( binaryCalls != expectedBinary || fallbackCalls != expectedFallback )); then
    fail "$description" "expected binary/fallback calls $expectedBinary/$expectedFallback" \
      "got $binaryCalls/$fallbackCalls"
    return
  fi
  if [[ "$buffer" != "$expectedBuffer" ]]; then
    fail "$description" "expected buffer '$expectedBuffer'" "got '$buffer'"
    return
  fi
  if [[ -f "$workDir/fallback-args" && "$(<"$workDir/fallback-args")" != 0 ]]; then
    fail "$description" "fallback received $(<"$workDir/fallback-args") arguments"
    return
  fi
  if [[ -f "$workDir/default-args" && "$(<"$workDir/default-args")" != 0 ]]; then
    fail "$description" "_default received $(<"$workDir/default-args") arguments"
    return
  fi
  if [[ "$(<"$workDir/comps-kubectl")" != kubectl_fzf_completion ]]; then
    fail "$description" "native registration was not restored: $(<"$workDir/comps-kubectl")"
    return
  fi
  print -r -- "ok   $description"
}

respond()
{
  print -rl -- "$@" >"$workDir/response"
  : >"$workDir/exit"
}

respond_exit()
{
  : >"$workDir/response"
  print -r -- "$1" >"$workDir/exit"
}

# Native completion cannot remove -A elsewhere on the line, so a removal
# response delegates to kubectl instead of applying an invalid selection.
respond "completion=web-server-1 -n web" "remove-word=-A"
check_fallback "-A removal delegates to kubectl" \
  "kubectl get pods -A "

respond "completion=web-server-1" "remove-word=--all-namespaces"
check_fallback "the long all-namespaces form delegates too" \
  "kubectl get pods --all-namespaces "

respond "completion=web-server-1 -n web"
check_line "without a removal the rest of the line is untouched" \
  "kubectl get pods -A " \
  "kubectl get pods -A web-server-1 -n web "

respond "completion=tier=control-plane"
check_line "a selector value keeps -A" \
  "kubectl get pods -A -l " \
  "kubectl get pods -A -l tier=control-plane "

respond "completion=mypod -n web" "remove-word=-A"
check_fallback "a removal response leaves unrelated flags untouched" \
  "kubectl get pods -A --context minikube "

respond "completion=mypod -n web"
check_args "the words are handed over one argv entry each" \
  "kubectl get pods -A " \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=3] [--] [get] [pods] [-A] []"

# The point of the words protocol: a quoted value keeps its space and arrives as
# one argument, with the quoting stripped the way kubectl would see it.
respond "completion=mypod -n web"
check_args "a quoted value holding a space stays one argument" \
  "kubectl get pods -l \"app=my app\" " \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=4] [--] [get] [pods] [-l] [app=my app] []"

# ... and the line keeps the quotes the user typed.
respond "completion=mypod -n web"
check_line "a quoted value is written back as typed" \
  "kubectl get pods -l \"app=my app\" " \
  "kubectl get pods -l \"app=my app\" mypod -n web "

respond "completion=mypod -n web"
check_line "a kubectl alias uses native completion without being rewritten" \
  "k get pods " "k get pods mypod -n web "
check_line "a multiword kubectl alias uses native completion" \
  "kg pods " "kg pods mypod -n web "
check_args "a multiword alias sends only its expanded kubectl arguments" \
  "kg pods " \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=2] [--] [get] [pods] []"

respond "completion=mypod -n web" "remove-word=-A"
check_fallback "a removal after a pipe keeps the whole line untouched" \
  "cat f.yaml | kubectl get pods -A "

respond "completion=mypod -n web"
check_line "spacing before the pipe is not reflowed" \
  "cat  f.yaml   |kubectl get pods " \
  "cat  f.yaml   |kubectl get pods mypod -n web "

respond "completion=mypod -n web"
check_args "only the last command is sent to the binary" \
  "cat f.yaml | kubectl get pods " \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=2] [--] [get] [pods] []"

# A command that is not kubectl is none of our business, whatever precedes it.
respond "completion=should-not-be-used"
check_not_called "a non-kubectl command after a pipe is left to the shell" \
  "kubectl get pods -oyaml|gre"

respond "completion=should-not-be-used"
check_not_called "an operator inside quotes does not split the command" \
  "grep -l 'a|b' "

# A command substitution the user merely typed must not run on a Tab press.
# The payload writes its file through a redirection so it holds no space, which
# keeps it a single word once the plugin re-splits the line.
respond "completion=web-server-1 -n web"
check_line 'a typed $(...) is passed through inertly' \
  "kubectl get pods -l \"\$(>$workDir/pwned)\" " \
  "kubectl get pods -l \"\$(>$workDir/pwned)\" web-server-1 -n web "
(( testCount++ ))
if [[ -e "$workDir/pwned" ]]; then
  fail "the typed command substitution must not be executed"
else
  print -r -- "ok   the typed command substitution was not executed"
fi

respond_exit 6
check_line "exit code 6 leaves the line to the default completion" \
  "kubectl get frobnicate " \
  "kubectl get frobnicate "

# The value of a flag whose candidates kubectl-fzf has no idea about, --sort-by
# for instance, belongs to kubectl's own completion. What the shell has to get
# right is handing that position over untouched.
respond_exit 6
check_fallback "a declined flag value goes to the shell's own completion" \
  "kubectl get pods --sort-by "

# Finding nothing is a different refusal, and it has to end up in the same place.
respond_exit 5
check_fallback "finding nothing hands the line over the same way" \
  "kubectl get pods "

respond_exit 6
check_fallback "a declined value after a pipe keeps the prefix" \
  "cat f.yaml | kubectl get pods --sort-by "

# Which side owns the position is decided in the binary, from the flag name, so
# the flag and the word being started both have to arrive intact. --context used
# to be read as a boolean here, which offered a pod list for a context name.
respond "completion=prod"
check_args "the flag governing the position is reported with it" \
  "kubectl get pods -n kube-system --context " \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=5] [--] [get] [pods] [-n] [kube-system] [--context] []"

# Completing the flag itself is not completing its value, and kubectl knows the
# flag names.
respond_exit 6
check_args "the attached form arrives whole" \
  "kubectl get pods --context=" \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=2] [--] [get] [pods] [--context=]"

# A context is named by the kubeconfig, so it comes back as a bare name: no
# namespace is pinned by picking one, and nothing on the line contradicts it.
respond "completion=prod"
check_line "a context is completed from the kubeconfig" \
  "kubectl get pods --context " \
  "kubectl get pods --context prod "

respond "completion=prod"
check_line "the namespace the user typed survives the context they pick" \
  "kubectl get pods -n kube-system --context " \
  "kubectl get pods -n kube-system --context prod "

respond "completion=mypod -n web" "remove-word=-A"
check_fallback "a boolean flag still delegates when removal is required" \
  "kubectl get pods -A "

respond "completion=mypod"
check_line "a value already given leaves the next word to us" \
  "kubectl get pods --context minikube " \
  "kubectl get pods --context minikube mypod "

# A command is completed wherever the cursor happens to be, not only at the end
# of the line. Reading the line is zsh's own job here, so a word behind the
# cursor is context rather than a reason to give up.
respond "completion=scaledobjects.keda.sh"
check_line_at "a resource type is completed in front of a namespace flag" \
  "kubectl get sca" " -n kube-system" \
  "kubectl get scaledobjects.keda.sh" " -n kube-system"

respond "completion=scaledobjects.keda.sh"
check_args_at "the words behind the cursor are sent, and the cursor with them" \
  "kubectl get sca" " -n kube-system" \
  "[k8s_completion] [--protocol=2] [--no-line-edits] [--cursor=1] [--] [get] [sca] [-n] [kube-system]"

respond "completion=coredns-64897985d-nrblm"
check_line_at "the whole word under the cursor is replaced, not just its start" \
  "kubectl get pods cor" "edns" \
  "kubectl get pods coredns-64897985d-nrblm " ""

respond "completion=coredns-1"
check_line_at "a command after a pipe is completed in the middle of the line" \
  "cat f.yaml |kubectl get pods cor" " -n kube-system" \
  "cat f.yaml |kubectl get pods coredns-1" " -n kube-system"

respond "completion=mypod -n web" "remove-word=-A"
check_fallback_at "a mid-line removal leaves the line and cursor untouched" \
  "kubectl get pods -A " " -o yaml"

respond "completion=mypod -n web" "remove-word=-A"
check_fallback_at "a mid-line removal after a pipe is untouched" \
  "cat f.yaml | kubectl get pods -A " " -o yaml"

# A cursor sitting against the next word is on that word, which is zsh's own
# reading of the line and the one the user's other completions follow.
respond "completion=mypod"
check_line_at "the word the cursor abuts is the one completed" \
  "kubectl get pods " "-o yaml" \
  "kubectl get pods mypod" " yaml"

# The verb belongs to kubectl's own completion, wherever the cursor sits.
respond "completion=should-not-be-used"
check_not_called "a verb being typed is left to the shell" \
  "kubectl ge"

# Cobra's generated completion registers itself when its body first runs. Two
# completions in one shell prove that a fallback cannot displace native dispatch.
: >"$workDir/response"
print -r -- 6 >"$workDir/exit"
: >"$workDir/response.1"
print -r -- 6 >"$workDir/exit.1"
print -r -- 'completion=mypod' >"$workDir/response.2"
: >"$workDir/exit.2"
got=$(press_tab "kubectl get pods " 1 0 2)
check_invocations "Cobra fallback preserves native registration across two Tabs" \
  "$got" "kubectl get pods mypod " 2 1
rm -f "$workDir/response.1" "$workDir/response.2" "$workDir/exit.1" "$workDir/exit.2"

respond_exit 6
touch "$workDir/empty/fallback-file"
export KFZF_NO_KUBECTL=1
got=$(press_tab "kubectl get pods --sort-by fall")
unset KFZF_NO_KUBECTL
check_invocations "missing _kubectl reaches _default with no arguments" \
  "$got" "kubectl get pods --sort-by fallback-file " 1 0
rm -f "$workDir/empty/fallback-file"

export KFZF_MATCHER_TEST=1
respond_exit 1
got=$(press_tab "kubectl get pods ")
unset KFZF_MATCHER_TEST
check_invocations "an unexpected binary error runs only once under matcher retries" \
  "$got" "kubectl get pods " 1 0

export KFZF_MATCHER_TEST=1 KFZF_FALLBACK_STATUS=1
respond_exit 5
got=$(press_tab "kubectl get pods ")
unset KFZF_MATCHER_TEST KFZF_FALLBACK_STATUS
check_invocations "matcher retries invoke only the fallback after one decline" \
  "$got" "kubectl get pods " 1 3

export KFZF_MATCHER_TEST=1 KFZF_FALLBACK_STATUS=1
respond "completion=mypod -n web" "remove-word=-A"
got=$(press_tab "kubectl get pods -A ")
unset KFZF_MATCHER_TEST KFZF_FALLBACK_STATUS
check_invocations "a removal response cannot reopen the binary under matcher retries" \
  "$got" "kubectl get pods -A " 1 1

export KFZF_MATCHER_TEST=1 KUBECTL_FZF_COMPLETION_BIN="$workDir/missing"
respond "completion=mypod"
got=$(press_tab "kubectl get pods ")
unset KFZF_MATCHER_TEST KUBECTL_FZF_COMPLETION_BIN
check_invocations "a missing completion binary falls back without retries" \
  "$got" "kubectl get pods " 0 1

respond "completion=mypod"
got=$(press_tab "kubectl get pods " 1 0 1 $'\C-D')
check_invocations "list-only completion never invokes the binary" \
  "$got" "kubectl get pods " 0 1

respond "completion=app=web-server-1"
check_line_at "a quoted completion does not add a space inside the quotes" \
  "kubectl get pods -l \"app=web" "\"" \
  "kubectl get pods -l \"app=web-server-1\"" ""

# Native registration is command-scoped, so sourcing must never change Tab.
check_tab_binding()
{
  local description="$1" setup="$2" expected="$3" got
  (( testCount++ ))
  got=$(zsh -f -c "
    autoload -Uz compinit && compinit -u -d '$workDir/binding-zcompdump'
    $setup
    source '$pluginDir/kubectl_fzf.plugin.zsh'
    bindkey '^I'")
  if [[ "$got" == "$expected" ]]; then
    print -r -- "ok   $description"
  else
    fail "$description" "expected binding '$expected'" "got '$got'"
  fi
}

check_tab_binding "a custom Tab widget is left untouched" \
  'my_tab_widget() { : }; zle -N my_tab_widget 2>/dev/null; bindkey "^I" my_tab_widget' \
  '"^I" my_tab_widget'
check_tab_binding "the stock Tab widget is left untouched" \
  'bindkey "^I" expand-or-complete' \
  '"^I" expand-or-complete'
check_tab_binding "an unbound Tab stays unbound" \
  'bindkey -r "^I" 2>/dev/null' \
  '"^I" undefined-key'
check_tab_binding "sourcing twice still does not claim Tab" \
  "bindkey '^I' expand-or-complete; source '$pluginDir/kubectl_fzf.plugin.zsh'" \
  '"^I" expand-or-complete'

print -r -- ""
print -r -- "$((testCount - failures))/$testCount passed"
exit $(( failures > 0 ))
