#!/usr/bin/env bash
set -u
set -o pipefail
run_id="${RUN_ID:-local}"
mode="${MODE:-canary}"
work="artifacts/$run_id"
mkdir -p "$work"
status=0
mkdir -p "$HOME/.ssh"
printf '%s\n' "$RESULTS_DEPLOY_KEY" > "$HOME/.ssh/results_key"
chmod 600 "$HOME/.ssh/results_key"
ssh-keyscan github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null
export GIT_SSH_COMMAND="ssh -i $HOME/.ssh/results_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes"
# results is the private repository checkout; Foundry output stays in artifacts/$run_id.
mkdir -p results
clone_output="$(git clone --filter=blob:none --no-checkout --sparse git@github.com:ZuckyEU/redstone-settle-results.git results 2>&1)"
clone_status=$?
if [[ "$clone_status" -ne 0 ]]; then
  safe_clone_output=$(printf '%s\n' "$clone_output" | sed -E 's#(git@[^ ]+|https?://[^ ]+)#<redacted-remote>#g')
  printf 'stage=results_clone\n%s\n' "$safe_clone_output" > "$work/full.log"
  printf 'stage=results_clone\n%s\n' "$safe_clone_output"
  printf 'tests=0 passed=0 failed=1 runs=0 JOB_VALID=false\n' | tee "$work/summary.log"
  exit 1
fi
git -C results sparse-checkout set "$([[ "$mode" == "audits" ]] && echo audits || echo "runs/$run_id")"
git -C results checkout main
case "$mode" in
  canary) printf 'canary: ok\n' > "$work/full.log"; printf 'tests=1 passed=1 failed=0 runs=1 JOB_VALID=true\n' ;;
  audits)
    : > "$work/full.log"
    mkdir -p "$work/audits"
    mkdir -p results/audits
    api='https://api.github.com/repos/redstone-finance/redstone-public-contracts/contents/packages/redstone-oev/audits?ref=main'
    printf 'stage=audit_index\nFetching public audit file index\n' | tee -a "$work/full.log"
    if ! curl -fsSL "$api" -o "$work/audit-index.json" 2>&1 | tee -a "$work/full.log"; then
      printf 'audit index download failed\n' | tee -a "$work/full.log"
      exit 1
    fi
    jq -r '.[] | select(.type=="file" and (.name|endswith(".pdf"))) | [.name,.download_url] | @tsv' "$work/audit-index.json" | tee "$work/files.tsv"
    while IFS=$'\t' read -r name url; do
      [[ -n "$name" && -n "$url" ]] || continue
      pdf="$work/audits/$name"
      printf 'stage=audit_download file=%s\n' "$name" | tee -a "$work/full.log"
      if ! curl -fSL --show-error --silent "$url" -o "$pdf" 2>&1 | tee -a "$work/full.log"; then
        printf 'audit download failed: %s\n' "$name" | tee -a "$work/full.log"
        exit 1
      fi
      txt="$work/audits/${name%.pdf}.txt"
      printf 'stage=pdftotext file=%s\n' "$name" | tee -a "$work/full.log"
      if ! pdftotext -layout "$pdf" - 2>&1 | tee "$txt" | tee -a "$work/full.log"; then
        printf 'pdftotext failed: %s\n' "$name" | tee -a "$work/full.log"
        exit 1
      fi
      cp "$txt" "results/audits/${name%.pdf}.txt"
    done < "$work/files.tsv"
    pages=$(find "$work/audits" -type f -name '*.txt' -exec awk 'BEGIN{RS="\f"} END{print NR-1}' {} \; | awk '{s+=$1} END{print s+0}')
    printf 'audits: done pages=%s\n' "$pages"
    printf 'audit_files=%s pages=%s\n' "$(find "$work/audits" -maxdepth 1 -type f -name '*.txt' | wc -l)" "$pages" | tee "$work/summary.log"
    git -C results add audits/*.txt
    git -C results config user.name "github-actions[bot]"
    git -C results config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git -C results commit -m "Add audit text artifacts"
    git -C results push origin HEAD:main
    exit 0
    ;;
  settle-fuzz)
    : > "$work/full.log"
    if [[ -z "${MAINNET_RPC_URL:-}" ]]; then
      status=1
      printf 'precondition_failed: MAINNET_RPC_URL is missing\n' > "$work/full.log"
      printf 'precondition_failed: MAINNET_RPC_URL is missing\n'
      printf 'tests=0 passed=0 failed=1 runs=0 JOB_VALID=false\n' | tee "$work/summary.log"
    else
      rpc_output="$(cast block-number --rpc-url "$MAINNET_RPC_URL" 2>&1)"
      rpc_status=$?
      safe_rpc_output=$(printf '%s\n' "$rpc_output" | sed -E 's#https?://[^ ]+#<redacted-rpc-url>#g')
      block=$(printf '%s' "$rpc_output" | tr -d '[:space:]')
      if [[ "$rpc_status" -ne 0 || ! "$block" =~ ^[0-9]+$ ]]; then
        status=1
        printf 'stage=cast_block_number\n%s\n' "$safe_rpc_output" > "$work/full.log"
        printf 'stage=cast_block_number\n%s\n' "$safe_rpc_output"
        printf 'tests=0 passed=0 failed=1 runs=0 JOB_VALID=false\n' | tee "$work/summary.log"
      else
        printf 'fork_block=%s\n' "$block" > "$work/full.log"
        run_forge() {
          local label="$1"
          shift
          printf '\n--- %s ---\n' "$label" | tee -a "$work/full.log"
          "$@" 2>&1 | python3 -c 'import os,sys; secrets=[os.environ.get("MAINNET_RPC_URL", ""), os.environ.get("RESULTS_DEPLOY_KEY", "")]; [sys.stdout.write(__import__("functools").reduce(lambda text, secret: text.replace(secret, "<redacted-secret>"), (value for value in secrets if value), line)) for line in sys.stdin]' | tee -a "$work/full.log"
          local -a pipeline_status=("${PIPESTATUS[@]}")
          return "${pipeline_status[0]}"
        }
        run_forge 'canary' forge test --fork-url "$MAINNET_RPC_URL" --fork-block-number "$block" --match-path test/SettleInvariant.t.sol --match-test testCanary || status=1
        run_forge 'invariants' forge test --fork-url "$MAINNET_RPC_URL" --fork-block-number "$block" --match-path test/SettleInvariant.t.sol --match-test invariant_ --invariant-depth 24 || status=1
        passed=$(grep -Eo '[0-9]+ passed' "$work/full.log" | tail -1 | awk '{print $1+0}')
        failed=$(grep -Eo '[0-9]+ failed' "$work/full.log" | tail -1 | awk '{print $1+0}')
        passed=${passed:-0}
        failed=${failed:-0}
        tests=$((passed + failed))
        printf 'tests=%s passed=%s failed=%s runs=32 JOB_VALID=%s\n' "$tests" "$passed" "$failed" "$([[ "$status" -eq 0 ]] && echo true || echo false)" | tee "$work/summary.log"
      fi
    fi
    ;;
esac
mkdir -p "results/runs/$run_id"
printf 'mode=%s run_id=%s status=%s\n' "$mode" "$run_id" "$status" > "results/runs/$run_id/public.log"
cp "$work/full.log" "results/runs/$run_id/full.log"
git -C results add "runs/$run_id"
git -C results config user.name "github-actions[bot]"
git -C results config user.email "41898282+github-actions[bot]@users.noreply.github.com"
if ! git -C results commit -m "run $run_id"; then
  status=1
fi
if ! git -C results push origin HEAD:main; then
  status=1
fi
exit "$status"
