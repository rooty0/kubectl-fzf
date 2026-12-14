### Using `k` with `kubecolor` and autocompletion

This recipe is zsh-only and uses native `compsys` registration. It does not
change the Tab binding or rewrite the command line during completion. Bash
auto-registers kubectl aliases when the plugin is sourced, and fish resolves
aliases through function introspection, but neither can register a completion
for a shell function in this way.

If you're like me and use `k` not just as an alias for `kubectl` but for
something like:

```zsh
alias k="kubecolor --force-colors=truecolor"
```

then `k` will always force colors, while plain `kubectl` can still be used when
you want to pipe uncolored output to files.

To get autocompletion working for `k` as well, remove the `alias k=...` line from
your `~/.zshrc` and add the following after `compinit` and kubectl's own
completion have been initialized:

```zsh
source ~/.kubectl_fzf.plugin.zsh # or whatever you named the plugin file
k() {
  kubecolor --force-colors=truecolor "$@"
}

_kubectl_fzf_k() {
  words[1]=kubectl
  kubectl_fzf_completion "$@"
}
compdef _kubectl_fzf_k k
```

Changing `words[1]` affects only the completion-local command context. It lets
kubectl's own completion handle declined requests without changing the visible
command from `k` to `kubectl`.

Native completion cannot remove `-A` or another word outside the current
completion position. Requests whose answers would require that kind of edit
fall back to kubectl's own completion before fzf opens. The fish integration
retains the buffer-editing behavior.
