KUBECTL_FZF_COMPLETION_BIN=${KUBECTL_FZF_COMPLETION_BIN:-kubectl-fzf-completion}

# Example debugging: kubectl-fzf-completion k8s_completion "get pods -n "

__kubectl_fzf_debug()
{
  local file="$KUBECTL_FZF_COMP_DEBUG_FILE"
  if [[ -n ${file} ]]; then
    echo "$*" >>"${file}"
  fi
}

__kubectl_fzf_native_fallback()
{
  if (( ! $+functions[_kubectl] )); then
    _default
    return
  fi

  local nativeCompletion=$_comps[kubectl]
  {
    _kubectl
  } always {
    # Generated Cobra completion registers itself for kubectl when its body
    # first runs. Keep that internal registration from replacing the native one.
    _comps[kubectl]=$nativeCompletion
  }
}

# $1 is the completion function to use for a declined request, $2 is the cursor
# offset, and the remaining arguments are the kubectl words starting with the
# verb. Keeping this interface independent of ZLE makes it usable by wrappers
# for commands such as kubens as well as by kubectl itself.
__kubectl_fzf_native_complete()
{
  setopt localoptions noshwordsplit noksh_arrays noposixbuiltins
  local fallback=$1
  local -i cursor=$2
  shift 2

  local rawOutput completionOutput line insertionSuffix afterCompletedWord currentWord
  local -i exitCode suffixLength
  local -a requestComp requestWords removeWords
  requestWords=("$@")
  requestComp=(${=KUBECTL_FZF_COMPLETION_BIN} k8s_completion --protocol=2 --no-line-edits \
    "--cursor=$cursor" -- "${requestWords[@]}")

  if [[ -z $compstate[insert] ]] || (( ${_matcher_num:-1} > 1 )); then
    "$fallback"
    return
  fi
  if ! command -v "${requestComp[1]}" >/dev/null 2>&1; then
    "$fallback"
    return
  fi

  __kubectl_fzf_debug "About to call: ${(q-)requestComp}"
  rawOutput=$("${requestComp[@]}")
  exitCode=$?
  __kubectl_fzf_debug "raw output: ${rawOutput}, exit code ${exitCode}"

  if (( exitCode == 5 || exitCode == 6 )); then
    "$fallback"
    return
  fi
  # The binary has already run. Do not let matcher retries repeat it or reopen
  # an interactive picker after an unexpected failure.
  (( exitCode == 0 )) || return 0

  completionOutput=""
  removeWords=()
  for line in "${(@f)rawOutput}"; do
    case $line in
      completion=*) completionOutput="${line#completion=}" ;;
      remove-word=*) removeWords+=("${line#remove-word=}") ;;
      "") ;;
      *) __kubectl_fzf_debug "Ignoring unknown response line '$line'" ;;
    esac
  done

  # An older binary does not recognise --no-line-edits. Its removal response is
  # still safe to decline, although the picker may already have been shown.
  if (( ${#removeWords[@]} )); then
    "$fallback"
    return 0
  fi

  [[ -n $completionOutput ]] || return 0

  __kubectl_fzf_debug "completion: '$completionOutput', PREFIX='$PREFIX', SUFFIX='$SUFFIX', RBUFFER='$RBUFFER'"
  insertionSuffix=" "
  if [[ -z $compstate[quote] ]]; then
    afterCompletedWord=$RBUFFER
    currentWord=${words[CURRENT]}
    # Without COMPLETE_IN_WORD, SUFFIX is empty even when text from the current
    # word remains to the right of the cursor. Find that text from the raw word.
    for (( suffixLength = ${#currentWord}; suffixLength > 0; suffixLength-- )); do
      if [[ $RBUFFER == "${currentWord[-suffixLength,-1]}"* ]]; then
        afterCompletedWord=${RBUFFER[suffixLength+1,-1]}
        break
      fi
    done
    [[ $afterCompletedWord == [[:space:]]* ]] && insertionSuffix=""
  else
    insertionSuffix=""
  fi
  compadd -U -Q -S "$insertionSuffix" -- "$completionOutput"
}

kubectl_fzf_completion()
{
  setopt localoptions noshwordsplit noksh_arrays noposixbuiltins
  if (( CURRENT <= 2 )); then
    __kubectl_fzf_native_fallback
    return
  fi
  __kubectl_fzf_native_complete __kubectl_fzf_native_fallback \
    $(( CURRENT - 2 )) "${(@Q)words[2,-1]}"
}

if (( ! $+functions[compdef] )); then
  print -u2 "kubectl-fzf: initialize compsys with compinit before sourcing this plugin"
  return 0
fi

compdef kubectl_fzf_completion kubectl
