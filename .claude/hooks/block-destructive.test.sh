#!/usr/bin/env bash
set -uo pipefail
HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/block-destructive.sh"

FX=$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/block-destructive-test.XXXXXX")
trap 'rm -rf "$FX"' EXIT
for b in main feat; do
  git init -q -b main "$FX/$b"
  git -C "$FX/$b" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  git -C "$FX/$b" remote add gitea git@gitea.example:o/r.git
  git -C "$FX/$b" remote add origin git@github.com:o/r.git
  mkdir -p "$FX/$b/sub/dir"
done
git -C "$FX/feat" checkout -q -b feature
git -C "$FX/feat" checkout -q -b no-upstream
git -C "$FX/feat" checkout -q feature
git -C "$FX/feat" config branch.feature.remote gitea
git -C "$FX/feat" config branch.feature.merge refs/heads/feature

pass=0 fail=0
check() {
  local want=$1 where=$2 cmd=$3 got rc
  jq -n --arg c "$cmd" --arg d "$FX/$where" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}' \
    | (cd "$FX/$where" && "$HOOK") >/dev/null 2>&1
  rc=$?
  case $rc in 0) got=allow ;; 2) got=block ;; *) got="exit $rc" ;; esac
  if [[ $got == "$want" ]]; then ((pass++)); else ((fail++)); printf 'FAIL want %-5s got %-6s [%s] %s\n' "$want" "$got" "$where" "$cmd"; fi
}

check block feat 'git push gitea main'
check block feat 'git push --force gitea main'
check block feat 'git push -f gitea main'
check block feat 'git push --force-with-lease gitea main'
check block feat 'git push gitea HEAD:main'
check block feat 'git push gitea +main'
check block feat 'git push gitea feature:refs/heads/main'
check block feat 'git push gitea :main'
check block feat 'git push gitea --delete main'
check block feat 'git push --all gitea'
check block feat 'git push --mirror gitea'
check block main 'git push'
check block main 'git push gitea'
check block main 'git push -u gitea HEAD'
check block feat 'git -C ../main push'
check block feat 'git -c push.default=current push gitea main'
check block feat 'cd ../main && git push'
check block feat 'git push origin feature'
git -C "$FX/feat" checkout -q no-upstream
check block feat 'git push'
git -C "$FX/feat" checkout -q feature
check block feat 'git push git@github.com:o/r.git feature'
check block feat 'git push -u gitea feature && git push gitea main'
check allow feat 'git push'
check allow feat 'git push gitea'
check allow feat 'git push -u gitea feature'
check allow feat 'git push -u gitea HEAD'
check allow feat 'git push --force-with-lease gitea feature'
check allow feat 'git push --force-with-lease=feature gitea feature'
check allow feat 'git -C . push gitea feature:feature'
check allow feat 'git push --dry-run gitea main'
check allow feat 'git push gitea main:feature'
check block feat 'git push gitea heads/main'
check block feat 'git push gitea refs/heads/main'
check block feat "git push gitea 'refs/heads/*:refs/heads/*'"
check block feat $'(( x = 1<<2 ))\ngit push gitea main'
check allow feat $'(( x = 1<<2 ))\ngit push gitea feature'
check block feat $'git -C\ngit push gitea main'
check allow feat 'git -C'
check allow feat 'git -c'
check block feat 'git reset --hard'
check block feat 'git reset --hard HEAD~1'
check block feat 'git clean -f'
check block feat 'git clean -fd'
check block feat 'git clean -xfd'
check block feat 'git clean --force -d'
check block feat 'git branch -D old'
check block feat 'git branch --delete --force old'
check block feat 'git checkout .'
check block feat 'git checkout -- .'
check block feat 'git checkout HEAD -- .'
check block feat 'git checkout -f main'
check block feat 'git restore .'
check block feat 'git restore --staged --worktree .'
check block feat 'git stash clear'
check block feat 'git switch -f main'
check block feat 'git switch --discard-changes main'
check allow feat 'git switch main'
check allow feat 'git switch -c new-branch'
check allow feat 'git reset --soft HEAD~1'
check allow feat 'git reset HEAD file'
check allow feat 'git clean -n'
check allow feat 'git clean -fdn'
check allow feat 'git branch -d merged'
check allow feat 'git checkout main'
check allow feat 'git checkout -- file.txt'
check allow feat 'git restore --staged .'
check allow feat 'git restore file.txt'
check allow feat 'git status && git log --oneline -5'
check block feat 'rm -rf /'
check block feat 'rm -rf ~'
check block feat 'rm -rf ~/'
check block feat 'rm -rf $HOME'
check block feat 'rm -rf "${HOME}/stuff"'
check block feat 'rm -rf .'
check block feat 'rm -rf *'
check block feat 'rm -rf ..'
check block feat 'rm -rf ../main'
check block feat 'rm -rf /etc/foo'
check block feat 'rm -r -f /var/lib/x'
check block feat 'rm --recursive --force /opt'
check block feat 'rm -rf "$DIR"/'
check block feat 'rm -rf $(pwd)/x'
check block feat 'rm -rf .git'
check block feat 'cd .. && rm -rf feat'
check block feat 'cd / && rm -rf usr'
check block feat 'rm -rf /tmp'
check block feat 'sudo rm -rf /'
check allow feat 'rm -rf sub/dir'
check allow feat 'rm -rf ./sub'
check allow feat 'rm -rf sub/*'
check allow feat 'rm -rf /tmp/scratch/build'
check allow feat 'rm -f /etc/not-recursive-so-not-checked'
check allow feat 'rm file.txt'
check block feat 'kubectl delete namespace media'
check block feat 'kubectl delete ns media'
check block feat 'kubectl -n x delete ns y'
check block feat 'kubectl --context admin delete ns/media'
check block feat 'kubectl delete pods --all -n media'
check block feat 'kubectl delete pvc -A --all'
check block feat 'kubectl delete crd helmreleases.helm.toolkit.fluxcd.io'
check block feat 'mise exec -- kubectl delete namespace media'
check block feat 'mise x kubectl flux2 -- kubectl delete ns media'
check block feat 'mise x kubectl flux2 -- flux uninstall'
check block feat 'flux uninstall --silent'
check block feat 'flux delete kustomization apps'
check block feat 'talosctl reset -n 172.16.20.11'
check block feat 'talosctl -n 172.16.20.11 wipe disk sdb'
check block feat 'talosctl upgrade -n 172.16.20.11 -i ghcr.io/siderolabs/installer:v1.13.2'
check block feat 'talosctl apply-config -n 172.16.20.11 -f cp.yaml'
check block feat 'talosctl patch mc -n 172.16.20.11 --patch @p.yaml'
check block feat 'talosctl upgrade-k8s --to 1.34.0'
check block feat 'talosctl etcd remove-member cp-3'
check block feat 'mise exec -- talosctl -n 172.16.20.12 reset --graceful=false'
check block feat 'tofu apply'
check block feat 'tofu -chdir=infra/terraform destroy'
check block feat 'just apply'
check block feat 'just destroy'
check block feat 'just plan apply'
check block feat 'mise exec -- just apply'
check block feat "cd infra/terraform && sops exec-env secrets.sops.tfvars 'tofu destroy'"
check block feat "sops exec-file --input-type binary --filename secrets.tfvars secrets.sops.tfvars 'tofu apply --var-file={} tfplan'"
for pre in '' /run/current-system/sw/bin/ /home/x/.local/share/mise/shims/; do
  for env in '' 'KUBECONFIG=/k TALOSCONFIG=/t ' 'env -i A=1 ' 'env --unset A ' 'mise exec -- ' 'mise -C /repo x -- ' 'direnv exec . '; do
    check block feat "$env${pre}kubectl delete ns media"
    check block feat "$env${pre}kubectl --kuberc /k -v 4 --as-user-extra a=b delete ns media"
    check block feat "$env${pre}flux --context admin --cache-dir /c --kube-api-qps 5 uninstall"
    check block feat "$env${pre}flux -n media delete helmrelease x"
    check block feat "$env${pre}talosctl --talosconfig /t -e 172.16.20.10 -n 172.16.20.11 reset"
    check block feat "$env${pre}talosctl --context c upgrade"
    check block feat "$env${pre}tofu -chdir=infra/terraform apply tfplan"
    check block feat "$env${pre}just --justfile justfile --set a b apply"
    check block feat "$env${pre}sops --config /c --verbose exec-env secrets.sops.tfvars 'tofu destroy'"
    check allow feat "$env${pre}kubectl --context admin get ns"
    check allow feat "$env${pre}flux --context admin get all"
    check allow feat "$env${pre}just plan"
  done
done
check block feat "mise exec --command='kubectl delete ns media'"
check allow feat 'mise install kubectl'
check allow feat 'just plan'
check allow feat 'just lint'
check allow feat "sops exec-env secrets.sops.tfvars 'tofu init -upgrade'"
check allow feat 'kubectl get ns'
check allow feat 'kubectl -n media delete pod sonarr-0'
check allow feat 'kubectl delete ns media --dry-run=client'
check allow feat 'mise exec -- kubectl -n media describe pod x'
check allow feat 'flux get kustomizations -A'
check allow feat 'flux uninstall --dry-run'
check allow feat 'talosctl -n 172.16.20.11 apply-config -f cp.yaml --dry-run'
check allow feat 'talosctl upgrade-k8s --to 1.34.0 --dry-run'
check allow feat 'talosctl -n 172.16.20.11 etcd status'
check allow feat 'talosctl -n 172.16.20.11 dmesg'
check allow feat 'tofu plan'
check block feat 'echo ok; git push gitea main'
check block feat 'true | git reset --hard'
check block feat $'ls\ngit clean -fd'
check block feat 'bash -c "git push gitea main"'
check block feat "sh -lc 'kubectl delete ns media'"
check block feat 'eval git reset --hard'
check block feat 'env FOO=1 git push gitea main'
check block feat 'FOO=1 timeout 30 git push gitea main'
check block feat 'echo "$(git reset --hard)"'
check block feat 'x=`git clean -fd`'
check block feat '( cd sub && git reset --hard )'
check block feat '{ git branch -D x; }'
check block feat 'git status && rm -rf / 2>/dev/null'
check block feat 'git branch | xargs git branch -D'
check block feat 'git push gitea main 2>&1 | tail -5'
check allow feat 'git commit -m "never git push gitea main or git reset --hard"'
check allow feat "echo 'kubectl delete ns media'"
check allow feat 'grep -rn "rm -rf /" .'
check allow feat '# git push gitea main'
check allow feat $'cat > notes.md <<\'EOF\'\ngit push gitea main\nrm -rf /\nEOF\necho done'
check allow feat 'gh pr view 1 --json body | jq -r .body'
check allow feat $'git commit -m "$(cat <<\'EOF\'\nfix: don\'t git reset --hard, it\'s bad\nEOF\n)"'
check block feat $'git commit -m "$(cat <<\'EOF\'\nfix: it\'s fine\nEOF\n)" && git push gitea main'
out=$(printf 'not json' | "$HOOK" 2>&1); rc=$?
[[ $rc == 2 ]] && ((pass++)) || { ((fail++)); echo "FAIL unparseable input: exit $rc"; }
out=$(printf '{"tool_input":{}}' | "$HOOK" 2>&1); rc=$?
[[ $rc == 0 ]] && ((pass++)) || { ((fail++)); echo "FAIL empty command: exit $rc"; }
out=$(printf '{"tool_input":{"command":"ls"}}' | PATH=/nonexistent /bin/bash "$HOOK" 2>&1); rc=$?
[[ $rc == 2 && $out == *"jq is not installed"* ]] && ((pass++)) || { ((fail++)); echo "FAIL missing jq: exit $rc"; }

echo "$pass passed, $fail failed"
(( fail == 0 ))
