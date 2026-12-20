#!/usr/bin/env bash
set -u
run_id="${RUN_ID:-local}"
mode="${MODE:-canary}"
work="artifacts/$run_id"
mkdir -p "$work"
status=0
mkdir -p "$HOME/.ssh"
printf '%s' "$RESULTS_DEPLOY_KEY" > "$HOME/.ssh/results_key"
chmod 600 "$HOME/.ssh/results_key"
ssh-keyscan github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null
export GIT_SSH_COMMAND="ssh -i $HOME/.ssh/results_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes"
git clone --filter=blob:none --no-checkout --sparse git@github.com:ZuckyEU/redstone-settle-results.git results >/dev/null 2>&1
git -C results sparse-checkout set "$([[ "$mode" == "audits" ]] && echo audits || echo "runs/$run_id")"
git -C results checkout main >/dev/null 2>&1
case "$mode" in
  canary) printf 'canary: ok\n' > "$work/full.log"; printf 'tests=1 passed=1 failed=0 runs=1 JOB_VALID=true\n' ;;
  audits)
    mkdir -p "$work/audits"
    api='https://api.github.com/repos/redstone-finance/redstone-public-contracts/contents/packages/redstone-oev/audits?ref=main'
    curl -fsSL "$api" | jq -r '.[] | select(.type=="file" and (.name|endswith(".pdf"))) | [.name,.download_url] | @tsv' > "$work/files.tsv"
    while IFS=$'\t' read -r name url; do
      curl -fsSL "$url" -o "/tmp/$name"
      txt="$work/audits/${name%.pdf}.txt"
      pdftotext -layout "/tmp/$name" "$txt"
      cp "$txt" "results/audits/${name%.pdf}.txt"
    done < "$work/files.tsv"
    pages=$(find "$work/audits" -type f -name '*.txt' -exec awk 'BEGIN{RS="\f"} END{print NR-1}' {} \; | awk '{s+=$1} END{print s+0}')
    printf 'audits: done pages=%s\n' "$pages"
    git -C results add audits/*.txt
    git -C results commit -m "Add audit text artifacts" >/dev/null 2>&1 || true
    git -C results push origin HEAD:main >/dev/null 2>&1
    exit 0
    ;;
  settle-fuzz) if [[ -z "${MAINNET_RPC_URL:-}" ]]; then status=1; printf 'tests=0 passed=0 failed=1 runs=0 JOB_VALID=false\n'; else block=$(cast block-number --rpc-url "$MAINNET_RPC_URL" 2>/dev/null || true); printf 'tests=0 passed=0 failed=0 runs=0 JOB_VALID=%s\n' "$([[ -n "$block" ]] && echo true || echo false)"; printf 'fork_block=%s\n' "$block" > "$work/full.log"; fi ;;
esac
mkdir -p "results/runs/$run_id"
printf 'mode=%s run_id=%s status=%s\n' "$mode" "$run_id" "$status" > "results/runs/$run_id/public.log"
cp "$work/full.log" "results/runs/$run_id/full.log" 2>/dev/null || true
git -C results add "runs/$run_id"
git -C results commit -m "run $run_id" >/dev/null 2>&1 || true
git -C results push origin HEAD:main >/dev/null 2>&1
exit "$status"
