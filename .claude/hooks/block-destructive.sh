#!/usr/bin/env bash
# Claude Code PreToolUse hook (Bash): refuse shell commands that destroy work
# or state in a way git and Flux cannot undo. Exit 2 with the reason on stderr
# blocks the call and feeds that reason back to the agent; exit 0 allows it.
#
# A GUARD AGAINST MISTAKES, NOT A SECURITY BOUNDARY. It reads the command the
# way a shell would only roughly. It cannot see:
#   - commands inside a script file, a Makefile/justfile recipe, a git alias,
#     a shell function, or `ssh host '...'`
#   - a variable's value (`git push gitea "$BR"`), except that rm refuses a
#     target it cannot resolve
#   - `bash <<EOF` heredoc bodies (heredocs are skipped so their text does not
#     trigger false blocks), and `find -delete`, `dd`, `mv`, `shred`, etc.
#   - the effect of a manifest (`kubectl delete -f ns.yaml`, `helm uninstall`)
#   - a `git checkout`/`switch` earlier in the same command: the branch is
#     read before the command runs (a `cd` is followed, `git -C` too)
# Anyone determined, or a command built at runtime, gets past it.
#
# FAILS CLOSED: if jq is missing or the hook input is not valid JSON, every
# Bash call is blocked with a message saying why, and so is a command too
# large to lex within 20 s (settings.json gives the hook 30 s; a hook that
# times out is a non-blocking error, so the command would run). A guard that
# silently turns itself off is worse than a loud one. An input with no
# command is allowed. Speed: ~0.2 s for a 140 KB heredoc, ~1 s per 25 KB of
# dense shell, and an early exit when no guarded tool is named at all.
#
# What it blocks, and why each rule exists, is in block() calls below; the
# cases are pinned by .claude/hooks/block-destructive.test.sh. The owner runs
# anything blocked here from their own terminal.
#
# Parts adapted from mattpocock/skills misc/git-guardrails-claude-code
# (block-dangerous-git.sh), MIT License, Copyright (c) Matt Pocock.
set -uo pipefail
# Claude Code runs the command on any exit other than 2, so a crash in this
# script would let it through: turn every unexpected exit code into a block.
# shellcheck disable=SC2154  # rc is assigned inside the trap string
trap 'rc=$?; (( rc == 0 || rc == 2 )) || { echo "hook error $rc, blocking" >&2; exit 2; }' EXIT
export LC_ALL=C   # byte-indexed string slicing: fast and predictable
shopt -s extglob

PROTECTED_BRANCH_RE='^(main|master)$'

block() {
  echo "BLOCKED by .claude/hooks/block-destructive.sh: $1" >&2
  echo "This is a guard for this repo (AGENTS.md hard rules). If it is really needed, ask the owner to run it themselves; do not try to work around it." >&2
  exit 2
}

# ---------------------------------------------------------------- input
command -v jq >/dev/null 2>&1 \
  || block "jq is not installed, so the hook cannot read the command and blocks every Bash call. Install jq (apt install jq / mise use -g jq)."
INPUT=$(cat)
COMMAND=$(jq -er '.tool_input.command // ""' <<<"$INPUT" 2>/dev/null) \
  || block "the hook input could not be parsed as JSON, so the command was not checked."
[[ -z "${COMMAND//[[:space:]]/}" ]] && exit 0
# Fast path: no guarded tool named anywhere, nothing to parse.
[[ $COMMAND =~ (^|[^A-Za-z0-9_-])(git|rm|kubectl|flux2?|talosctl|tofu|terraform|just)([^A-Za-z0-9_-]|$) ]] || exit 0
CWD=$(jq -r '.cwd // empty' <<<"$INPUT" 2>/dev/null)
[[ -d "$CWD" ]] || CWD=$PWD

# ---------------------------------------------------------------- lexer
# lex STRING -> global array TOKS. Words are unquoted; a command boundary
# (; & && || | |& newline ( ) { }-groups, backticks) is the token $SEP.
# The body of every $(...) / `...` / <(...) is also pushed onto SUBCMDS to be
# checked as a command of its own, and stays in the word as literal text.
# Comments and heredoc bodies are dropped; redirect targets are dropped.
SEP=$'\x1f'
SUBCMDS=()

# Speed: bash's ${s:i:n} costs O(length of s), so a char-by-char lexer over a
# 100 KB command takes minutes. Every slice is taken from W, an 8 KB window of
# s starting at WB, and runs of ordinary characters are taken with one regex.
# The lexer's string is $s (dynamic scope: scan_paren and span read lex's).
win() { (( $1 >= WB && $1 + 1024 <= WB + 8192 )) || { WB=$1; W=${s:$1:8192}; }; }
sl() {   # sl OFFSET LEN -> R = that slice of $s
  if (( $2 > 4096 )); then R=${s:$1:$2}; return; fi
  (( $1 >= WB && $1 + $2 <= WB + 8192 )) || { WB=$1; W=${s:$1:8192}; }
  R=${W:$1-WB:$2}
}
RE_SQ="^[^']*"
RE_DQ='^[^"\\$`]*'
RE_BT='^[^`]*'
RE_NL=$'^[^\n]*'
RE_PAREN=$'^[^\'"\\\\()<\n]*'
RE_WORD=$'^[^\'"\\\\$`# \t\n;(){}|&<>]*'
span() {   # span OFFSET RE -> SPAN = length of the run matching RE at OFFSET
  local k=0 m
  while :; do
    win $(( $1+k )); [[ ${W:$1+k-WB:512} =~ $2 ]]; m=${#BASH_REMATCH[0]}; ((k+=m)); (( m < 512 )) && break
  done
  SPAN=$k
}
# scan_paren I -> END = index just after the ')' matching the '(' before I.
# Skips heredoc bodies, so an apostrophe in one does not open a quote.
scan_paren() {
  local i=$1 depth=1 q='' c hdd='' line
  while (( i < n )); do
    if [[ -z $q ]]; then span $i "$RE_PAREN"; ((i+=SPAN)); (( i < n )) || break; fi
    win $i; c=${W:i-WB:1}
    if [[ -z $q && $c == $'\n' && -n $hdd ]]; then
      while (( i < n )); do
        ((i++)); span $i "$RE_NL"; sl $i $SPAN; line=${R##+($'\t')}; ((i+=SPAN))
        [[ $line == "$hdd" ]] && break
      done
      hdd=''; continue
    fi
    if [[ -z $q && $c == '<' && ${W:i-WB:3} == '<<'[!\<] ]] && [[ ${W:i-WB:300} =~ ^\<\<-?[[:space:]]*[\'\"]?([A-Za-z0-9_]+) ]]; then
      hdd=${BASH_REMATCH[1]}; ((i+=2)); continue
    fi
    if [[ -n $q ]]; then
      if [[ $c == "\\" && $q == '"' ]]; then ((i++))
      elif [[ $c == "$q" ]]; then q=''
      fi
    else
      case $c in
        "'"|'"') q=$c ;;
        "\\") ((i++)) ;;
        '(') ((depth++)) ;;
        ')') ((depth--)); (( depth == 0 )) && { END=$((i+1)); return; } ;;
      esac
    fi
    ((i++))
  done
  END=$n
}

lex() {
  local s=$1 n=${#1} i=0 c c2 c1 word='' inword=0 skipnext=0 hd='' hd_strip=0 j delim line
  local W='' WB=-100000 R SPAN END
  TOKS=()
  emit() {
    if (( inword )); then
      if (( skipnext )); then skipnext=0
      elif [[ $hd == '?' ]]; then
        hd=$word
      else TOKS+=("$word")
      fi
    fi
    word=''; inword=0
  }
  sep() { emit; (( ${#TOKS[@]} )) && [[ ${TOKS[-1]} == "$SEP" ]] || TOKS+=("$SEP"); }
  subst() {   # subst START BODY_START : $(...) / <(...) from START, body from BODY_START
    scan_paren $2
    sl $2 $(( END-$2-1 )); SUBCMDS+=("$R")
    sl $1 $(( END-$1 )); word+=$R; inword=1; i=$END
  }
  while (( i < n )); do
    (( SECONDS < 20 )) || block "the command is too large to check within the hook's time budget (a hook that times out lets the command run). Split it up or write it to a script file first."
    span $i "$RE_WORD"
    if (( SPAN )); then sl $i $SPAN; word+=$R; inword=1; ((i+=SPAN)); continue; fi
    win $i; c=${W:i-WB:1}; c1=${W:i-WB+1:1}
    case $c in
      "'")
        span $((i+1)) "$RE_SQ"; sl $((i+1)) $SPAN
        word+=$R; inword=1; ((i+=SPAN+2)); continue ;;
      '"')
        ((i++)); inword=1
        while (( i < n )); do
          span $i "$RE_DQ"; sl $i $SPAN; word+=$R; ((i+=SPAN))
          win $i; c=${W:i-WB:1}; c2=${W:i-WB+1:1}
          if [[ $c == '"' || -z $c ]]; then break
          elif [[ $c == "\\" ]]; then
            if [[ $c2 == [\"\\\$\`] ]]; then word+=$c2; ((i+=2)); continue; fi
            word+=$c; ((i++)); continue
          elif [[ $c == '$' && $c2 == '(' ]]; then
            subst $i $((i+2)); continue
          elif [[ $c == '`' ]]; then
            span $((i+1)) "$RE_BT"; sl $((i+1)) $SPAN; SUBCMDS+=("$R")
            sl $i $((SPAN+2)); word+=$R; ((i+=SPAN+2)); continue
          fi
          word+=$c; ((i++))
        done
        ((i++)); continue ;;
      "\\")
        if [[ $c1 == $'\n' ]]; then ((i+=2)); continue; fi
        word+=$c1; inword=1; ((i+=2)); continue ;;
      '$')
        if [[ $c1 == '(' ]]; then subst $i $((i+2)); continue
        elif [[ $c1 == "'" ]]; then ((i++)); continue   # $'...' ~ '...'
        fi
        word+=$c; inword=1; ((i++)); continue ;;
      '`')
        span $((i+1)) "$RE_BT"; sl $((i+1)) $SPAN; SUBCMDS+=("$R")
        sl $i $((SPAN+2)); word+=$R; inword=1; ((i+=SPAN+2)); continue ;;
      '#')
        if (( ! inword )); then
          span $i "$RE_NL"; ((i+=SPAN)); continue
        fi
        word+=$c; ((i++)); continue ;;
      ' '|$'\t') emit; ((i++)); continue ;;
      $'\n')
        emit
        if [[ -n $hd && $hd != '?' ]]; then   # skip the heredoc body
          delim=$hd; hd=''
          while (( i < n )); do
            ((i++)); span $i "$RE_NL"; j=$((i+SPAN))
            sl $i $SPAN; line=$R
            (( hd_strip )) && line=${line##+($'\t')}
            i=$j
            [[ $line == "$delim" ]] && break
          done
        fi
        sep; ((i++)); continue ;;
      ';'|'('|')'|'{'|'}')
        if [[ $c == '(' && $c1 == '(' ]] && (( ! inword )); then
          # (( arithmetic )): skip it whole, so 1<<2 is not read as a heredoc
          sep; scan_paren $((i+1)); i=$END; sep; continue
        fi
        if [[ $c == [{}] ]] && { (( inword )) || [[ $c == '{' && $c1 != [[:space:]] ]]; }; then
          word+=$c; inword=1; ((i++)); continue   # brace expansion / ${...}, not a group
        fi
        sep; ((i++)); continue ;;
      '|') sep; ((i++)); [[ $c1 == [\|\&] ]] && ((i++)); continue ;;
      '&')
        if [[ $c1 == '>' ]]; then emit; ((i++)); c='>'; win $i; c1=${W:i-WB+1:1}
        else sep; ((i++)); [[ $c1 == '&' ]] && ((i++)); continue
        fi ;&
      '<'|'>')
        if [[ $c1 == '(' ]]; then subst $i $((i+2)); continue; fi   # <(...) >(...)
        [[ $word =~ ^[0-9]*$ ]] && { word=''; inword=0; }   # 2> : drop the fd
        emit
        win $i
        if [[ ${W:i-WB:3} == '<<<' ]]; then ((i+=3)); continue   # here-string: a plain word
        elif [[ ${W:i-WB:2} == '<<' ]]; then
          ((i+=2)); hd_strip=0; [[ ${W:i-WB:1} == '-' ]] && { hd_strip=1; ((i++)); }
          hd='?'; continue                                     # next word = delimiter
        fi
        while (( i < n )) && [[ ${W:i-WB:1} == [\<\>\&\|] ]]; do ((i++)); done
        if [[ ${W:i-WB:1} == [0-9-] && ${W:i-WB-1:1} == '&' ]]; then
          while (( i < n )) && [[ ${W:i-WB:1} == [0-9-] ]]; do ((i++)); done
        else
          skipnext=1                                           # the redirect target
        fi
        continue ;;
    esac
    word+=$c; inword=1; ((i++))
  done
  emit
}

# ---------------------------------------------------------------- helpers
SEGMENT_CWD=$CWD

git_in() { git -C "$1" "${@:2}" 2>/dev/null; }

resolve_path() {   # resolve_path RAW BASE -> absolute path, or "" if it has an unknown variable
  local p=$1 base=$2
  # shellcheck disable=SC2088  # matching a literal ~/ the shell did not expand
  case $p in
    '~') p=$HOME ;;
    '~/'*) p=$HOME/${p#\~/} ;;
  esac
  p=${p//\$\{HOME\}/$HOME}; p=${p//\$HOME/$HOME}
  [[ -n ${CLAUDE_PROJECT_DIR-} ]] && { p=${p//\$\{CLAUDE_PROJECT_DIR\}/$CLAUDE_PROJECT_DIR}; p=${p//\$CLAUDE_PROJECT_DIR/$CLAUDE_PROJECT_DIR}; }
  p=${p//\$\{PWD\}/$base}; p=${p//\$PWD/$base}
  [[ $p == *'$'* || $p == *'`'* ]] && { echo ''; return; }
  [[ $p == /* ]] || p=$base/$p
  realpath -m -- "$p"
}

# ---------------------------------------------------------------- git
check_git() {
  local dir=$SEGMENT_CWD args=() a sub
  while (( $# )); do
    case $1 in
      -C) dir=$(resolve_path "${2-}" "$dir"); [[ -n $dir ]] || dir=$SEGMENT_CWD; shift; (( $# )) && shift ;;
      -c|--git-dir|--work-tree|--namespace|--exec-path|--super-prefix|--config-env) shift; (( $# )) && shift ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  sub=${1-}; shift || true
  args=("$@")

  case $sub in
    push)    check_git_push "$dir" "${args[@]}" ;;
    reset)   for a in "${args[@]}"; do [[ $a == --hard ]] && block "git reset --hard throws away uncommitted work. Commit it on a branch (a WIP commit is fine) or use git restore on named files."; done ;;
    clean)
      local force=0 dry=0
      for a in "${args[@]}"; do
        [[ $a == --force ]] && force=1; [[ $a == --dry-run ]] && dry=1
        [[ $a == -[!-]* ]] && { [[ $a == *f* ]] && force=1; [[ $a == *n* ]] && dry=1; }
      done
      (( force && ! dry )) && block "git clean -f deletes untracked files for good. Run git clean -n to see the list and remove named files instead." ;;
    branch)
      local del=0 force=0
      for a in "${args[@]}"; do
        case $a in
          --delete) del=1 ;; --force) force=1 ;;
          -[!-]*) [[ $a == *D* ]] && { del=1; force=1; }; [[ $a == *d* ]] && del=1; [[ $a == *f* ]] && force=1 ;;
        esac
      done
      (( del && force )) && block "git branch -D force-deletes a branch even when it is not merged. Use git branch -d, which refuses unmerged work." ;;
    checkout|restore)
      local staged=0 worktree=0 dot=0
      for a in "${args[@]}"; do
        case $a in
          .|./|:/|'*'|':(top)'|':/*') dot=1 ;;
          -f|--force) [[ $sub == checkout ]] && block "git checkout -f discards local changes. Commit or stash them first." ;;
          --staged|-S) staged=1 ;; --worktree|-W) worktree=1 ;;
          -[!-]*) [[ $sub == restore && $a == *S* ]] && staged=1; [[ $sub == restore && $a == *W* ]] && worktree=1 ;;
        esac
      done
      if (( dot )) && ! [[ $sub == restore && $staged == 1 && $worktree == 0 ]]; then
        block "git $sub . discards every uncommitted change in the tree. Name the files to restore."
      fi ;;
    switch)
      for a in "${args[@]}"; do
        [[ $a == -f || $a == --force || $a == --discard-changes ]] && block "git switch $a discards local changes. Commit or stash them first."
      done ;;
    stash)
      [[ ${args[0]-} == clear ]] && block "git stash clear empties a stash stack shared by every worktree and session. Drop your own entry by its SHA instead." ;;
  esac
}

# git push: allowed for feature branches; blocked if any destination is a
# protected branch, if it pushes everything, or if it targets GitHub (a
# force-pushing mirror of Gitea main: anything pushed there is wiped).
check_git_push() {
  local dir=$1; shift
  local remote='' refspecs=() a dry=0 all=0
  while (( $# )); do
    case $1 in
      --dry-run|-n) dry=1 ;;
      --all|--mirror|--branches) all=1 ;;
      --repo=*) remote=${1#--repo=} ;;
      --repo|-o|--push-option|--receive-pack|--exec) shift ;;
      --*) ;;
      -*) [[ $1 == -[!-]*n* ]] && dry=1 ;;
      *) if [[ -z $remote ]]; then remote=$1; else refspecs+=("$1"); fi ;;
    esac
    shift
  done
  (( dry )) && return 0
  (( all )) && block "git push --all/--mirror pushes main too. Push your feature branch by name."

  local cur; cur=$(git_in "$dir" symbolic-ref -q --short HEAD)
  if [[ -z $remote ]]; then
    local push; push=$(git_in "$dir" rev-parse --abbrev-ref --symbolic-full-name '@{push}')
    if [[ -n $push ]]; then remote=${push%%/*}
    else remote=$(git_in "$dir" config "branch.$cur.pushRemote" || git_in "$dir" config remote.pushDefault || echo origin)
    fi
  fi
  local url; url=$(git_in "$dir" remote get-url --push "$remote" || echo "$remote")
  [[ $url == *github.com* ]] && block "push to GitHub ($remote). GitHub only gets main from Gitea's force-pushing mirror, so anything pushed there is wiped. Push to the gitea remote."

  (( ${#refspecs[@]} )) || refspecs=("$cur")
  local r src dst
  for r in "${refspecs[@]}"; do
    r=${r#+}
    if [[ $r == *:* ]]; then src=${r%%:*}; dst=${r#*:}; else src=$r; dst=$r; fi
    [[ -z $dst ]] && dst=$src
    [[ $dst == HEAD || $dst == @ ]] && dst=$cur
    dst=${dst#refs/}; dst=${dst#heads/}
    [[ $dst == *'*'* ]] && block "git push with a wildcard refspec ('$r') pushes main too. Push your feature branch by name."
    if [[ $dst =~ $PROTECTED_BRANCH_RE ]]; then
      block "git push to '$dst'. main only changes by merging a PR on Gitea; push a feature branch (git push -u gitea <branch>) and open a PR."
    fi
  done
}

# ---------------------------------------------------------------- rm
check_rm() {
  local recursive=0 targets=() a opts=1
  for a in "$@"; do
    if (( opts )) && [[ $a == -- ]]; then opts=0; continue; fi
    if (( opts )) && [[ $a == --* ]]; then [[ $a == --recursive ]] && recursive=1; continue; fi
    if (( opts )) && [[ $a == -?* ]]; then [[ $a == *[rR]* ]] && recursive=1; continue; fi
    targets+=("$a")
  done
  (( recursive )) || return 0

  # "The worktree" is the session's (its cwd), not wherever a `cd` went.
  local top main_root tmp_ok
  top=$(git_in "$CWD" rev-parse --show-toplevel || echo "${CLAUDE_PROJECT_DIR:-$CWD}")
  top=$(realpath -m -- "$top")
  main_root=$(git_in "$CWD" rev-parse --path-format=absolute --git-common-dir)
  [[ -n $main_root ]] && main_root=$(realpath -m -- "${main_root%/.git}") || main_root=$top
  local t p chk
  for t in "${targets[@]}"; do
    p=$(resolve_path "$t" "$SEGMENT_CWD")
    [[ -n $p ]] || block "rm -r on '$t': the hook cannot resolve that variable or substitution, and an empty one can turn it into rm -rf /. Spell the path out."
    chk=$p
    [[ $(basename -- "$t") == *[\*\?\[]* ]] && chk=$(dirname -- "$p")   # a glob: judge the directory it empties
    [[ $(basename -- "$p") == .git ]] && block "rm -r on a .git directory destroys the repository history."
    case $chk in
      /|"$HOME"|"$top"|"$main_root") block "rm -r on '$t' ($chk): /, home, the repo root or the worktree root." ;;
    esac
    [[ $top == "$chk"/* ]] && block "rm -r on '$t' ($chk) would delete the worktree itself."
    [[ $chk == "$top"/* ]] && continue
    tmp_ok=0
    for a in /tmp /var/tmp ${TMPDIR:+"${TMPDIR%/}"}; do [[ $chk == "$a"/* ]] && tmp_ok=1; done
    (( tmp_ok )) && continue
    block "rm -r on '$t' ($chk) is outside this worktree ($top). Only paths inside the worktree or under /tmp may be removed recursively."
  done
}

# ---------------------------------------------------------------- k8s / talos / flux / tofu
has_flag() { local f=$1 a; shift; for a in "$@"; do [[ $a == "$f" || $a == "$f="* ]] && return 0; done; return 1; }

positionals() {   # positionals VALUE_FLAG_RE ARGS... -> global array POS
  local re=$1 a; shift; POS=()
  while (( $# )); do
    a=$1; shift
    if [[ $a == -* ]]; then [[ $a != *=* && $a =~ $re ]] && shift; continue; fi
    POS+=("$a")
  done
}

check_kubectl() {
  positionals '^(-n|--namespace|--context|--kubeconfig|--cluster|--user|-s|--server|--token|--as|--as-group|--as-uid|--cache-dir|--certificate-authority|--client-certificate|--client-key|--request-timeout|--tls-server-name|-v|--v|-o|--output|-l|--selector|-f|--filename|-k|--kustomize|--field-selector|--grace-period|--timeout|--cascade|-c|--container)$' "$@"
  [[ ${POS[0]-} == delete ]] || return 0
  has_flag --dry-run "$@" && return 0
  local types=",${POS[1]-},"
  [[ $types =~ ,(ns|namespace|namespaces)(/[^,]*)?, ]] && block "kubectl delete namespace removes everything in it, PVC data included. Remove the app from git and let Flux prune it."
  [[ $types =~ ,(crd|crds|customresourcedefinition|customresourcedefinitions)(/|,|\.) ]] && block "kubectl delete crd deletes every resource of that kind cluster-wide."
  has_flag --all "$@" || has_flag -A "$@" || has_flag --all-namespaces "$@" \
    && block "kubectl delete --all / -A deletes every matching object. Delete named objects, or change git and let Flux prune."
  return 0
}

check_flux() {
  positionals '^(-n|--namespace|--context|--kubeconfig|--timeout|--cluster|--user|--server|--token|--as|-v|--verbosity)$' "$@"
  case ${POS[0]-} in
    uninstall) has_flag --dry-run "$@" || block "flux uninstall removes Flux and, with it, the cluster's GitOps control." ;;
    delete) block "flux delete of a Kustomization or HelmRelease prunes everything it manages. Remove it from git instead." ;;
  esac
  return 0
}

check_talosctl() {
  positionals '^(-n|--nodes|-e|--endpoints|--talosconfig|--context|-c|--cluster|--siderov1-keys-dir|-f|--file|-p|--patch|--patch-file|-m|--mode|--timeout|-i|--image|--to|--from)$' "$@"
  local sub=${POS[0]-}
  case $sub in
    reset|wipe) block "talosctl $sub wipes a node. That is a runbook step for the owner (design/runbook/)." ;;
    upgrade) block "talosctl upgrade reboots a node into a new OS image and has no --dry-run. Upgrades are a runbook step for the owner (design/runbook/)." ;;
    upgrade-k8s|apply-config|apply|patch|edit)
      has_flag --dry-run "$@" || block "talosctl $sub changes a live node. Run it with --dry-run to preview; applying is a runbook step for the owner (design/runbook/)." ;;
    etcd) [[ ${POS[1]-} == leave || ${POS[1]-} == remove-member ]] && block "talosctl etcd ${POS[1]} shrinks the etcd quorum." ;;
  esac
  return 0
}

check_tofu() {
  positionals '^(-chdir)$' "$@"
  case ${POS[0]-} in
    destroy) block "$TOOL destroy deletes the VMs/DNS it manages. OpenTofu is always applied by the owner, by hand." ;;
    apply) block "$TOOL apply changes VMs/DNS. OpenTofu is always applied by the owner, by hand; run plan instead." ;;
  esac
  return 0
}

# just is how this repo runs OpenTofu: `just apply` applies the saved plan
# without prompting, `just destroy` destroys.
check_just() {
  local a
  for a in "$@"; do
    [[ $a == apply || $a == destroy ]] && block "just $a runs tofu $a. OpenTofu is always applied by the owner, by hand; run just plan instead."
  done
  return 0
}

# ---------------------------------------------------------------- dispatch
# check_cmd WORDS... : strip wrappers, then route on the program name.
check_cmd() {
  local -a w=("$@")
  while (( ${#w[@]} )); do
    case ${w[0]} in
      *=*) [[ ${w[0]} =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] && { w=("${w[@]:1}"); continue; } ;;
    esac
    case ${w[0]##*/} in
      '{'|'!'|if|then|else|elif|do|while|until|time|nohup|command|builtin|exec|sudo|doas)
        w=("${w[@]:1}"); while [[ ${w[0]-} == -* ]]; do [[ ${w[0]} == -u ]] && w=("${w[@]:1}"); w=("${w[@]:1}"); done ;;
      env)
        w=("${w[@]:1}")
        while [[ ${w[0]-} == -* || ${w[0]-} =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do
          [[ ${w[0]} == -u || ${w[0]} == -C ]] && w=("${w[@]:1}"); w=("${w[@]:1}")
        done ;;
      nice|ionice) w=("${w[@]:1}"); while [[ ${w[0]-} == -* ]]; do [[ ${w[0]} == -n || ${w[0]} == -c ]] && w=("${w[@]:1}"); w=("${w[@]:1}"); done ;;
      timeout)
        w=("${w[@]:1}"); while [[ ${w[0]-} == -* ]]; do [[ ${w[0]} == -s || ${w[0]} == -k ]] && w=("${w[@]:1}"); w=("${w[@]:1}"); done
        w=("${w[@]:1}") ;;   # the duration
      xargs)
        w=("${w[@]:1}")
        while [[ ${w[0]-} == -* ]]; do [[ ${w[0]} =~ ^-[IndPLEsa]$ ]] && w=("${w[@]:1}"); w=("${w[@]:1}"); done ;;
      mise)
        [[ ${w[1]-} == exec || ${w[1]-} == x ]] || return 0
        local k
        for (( k=2; k<${#w[@]}; k++ )); do
          [[ ${w[k]} == -c || ${w[k]} == --command ]] && { check_string "${w[k+1]-}"; return 0; }
          [[ ${w[k]} == -- ]] && break
        done
        (( k < ${#w[@]} )) || return 0
        w=("${w[@]:k+1}") ;;
      bash|sh|zsh|dash|ksh)
        local k
        for (( k=1; k<${#w[@]}; k++ )); do
          [[ ${w[k]} == [-+]o ]] && { ((k++)); continue; }
          [[ ${w[k]} == -*c* && ${w[k]} != --* ]] && { check_string "${w[k+1]-}"; return 0; }
          [[ ${w[k]} == -* ]] || break
        done
        return 0 ;;
      eval) check_string "${w[*]:1}"; return 0 ;;
      sops)   # sops exec-env|exec-file FILE 'command': the last argument is a shell command
        [[ ${w[1]-} == exec-env || ${w[1]-} == exec-file ]] && (( ${#w[@]} > 3 )) && check_string "${w[-1]}"
        return 0 ;;
      *) break ;;
    esac
  done
  (( ${#w[@]} )) || return 0
  TOOL=${w[0]##*/}
  case $TOOL in
    cd|pushd)
      local d; d=$(resolve_path "${w[1]:-~}" "$SEGMENT_CWD"); [[ -n $d ]] && SEGMENT_CWD=$d ;;
    git) check_git "${w[@]:1}" ;;
    rm) check_rm "${w[@]:1}" ;;
    kubectl) check_kubectl "${w[@]:1}" ;;
    flux|flux2) check_flux "${w[@]:1}" ;;
    talosctl) check_talosctl "${w[@]:1}" ;;
    tofu|terraform) check_tofu "${w[@]:1}" ;;
    just) check_just "${w[@]:1}" ;;
  esac
  return 0
}

DEPTH=0
check_string() {
  (( DEPTH++ > 8 )) && return 0
  local saved_cwd=$SEGMENT_CWD
  lex "$1"
  local -a toks=("${TOKS[@]}") seg=() subs=("${SUBCMDS[@]}")
  SUBCMDS=()
  local t
  for t in "${toks[@]}" "$SEP"; do
    if [[ $t == "$SEP" ]]; then
      (( ${#seg[@]} )) && check_cmd "${seg[@]}"
      seg=()
    else
      seg+=("$t")
    fi
  done
  for t in "${subs[@]}"; do check_string "$t"; done
  SEGMENT_CWD=$saved_cwd
  ((DEPTH--))
}

check_string "$COMMAND"
exit 0
