#!/usr/bin/env bash
# jaci-model-profile.sh: switch the Jaci (OpenClaw) model chain.
#
#   jaci-model-profile.sh apply <profile> <base64-json>  apply chains sent by Windows:
#                                                        {"agent": [...], "image": [...]}
#   jaci-model-profile.sh <profile>                      apply a built-in profile (Toscanini down)
#   jaci-model-profile.sh status                         show the active chain and the profile it matches
#   jaci-model-profile.sh list                           show the built-in profiles
#
# Toscanini owns the table (cases jaci/agent and jaci/image). The Jaci distro is firewalled
# and cannot reach Toscanini, so there is no "sync" here: C:\scripts\Set-ModelProfile.ps1
# reads the table on Windows and calls "apply".
#
# The chain goes to agents.defaults, so the three agents (thiago, thilia, oficina) share it.
# A write restarts the gateway. OpenClaw logs "config hot reload applied" for changes under
# "agents", but the Telegram bot keeps the config it was created with, so existing chats
# would stay on the old model (seen on 2026-12-31, OpenClaw 2026.7.1-2).
#
# Every write copies openclaw.json to openclaw.json.bak-<timestamp>-profile-<name> first.
# Restore: cp <backup> ~/.openclaw/openclaw.json && systemctl --user restart openclaw-gateway
#
# Installed copy. Canonical: toscanini repo, deploy/model-routing/ (edit there, then
# run Install-ModelRouting.ps1 on Windows).
set -euo pipefail

export PATH="$HOME/.npm-global/bin:$PATH"
CFG="$HOME/.openclaw/openclaw.json"
PROFILES="anthropic third-party"

profile_json() {
  case "$1" in
    anthropic) cat <<'EOF'
{"agent":["openrouter/anthropic/claude-sonnet-5.5","openrouter/anthropic/claude-haiku-5.5","openrouter/deepseek/deepseek-v4-pro"],
 "image":["openrouter/anthropic/claude-haiku-5.5","openrouter/google/gemini-2.5-flash-lite"]}
EOF
    ;;
    third-party) cat <<'EOF'
{"agent":["openrouter/deepseek/deepseek-v4-pro","openrouter/deepseek/deepseek-v3.2"],
 "image":["openrouter/google/gemini-2.5-flash-lite","openrouter/anthropic/claude-haiku-5.5"]}
EOF
    ;;
    *) return 1 ;;
  esac
}

current() {
  python3 - "$CFG" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))["agents"]["defaults"]
print(json.dumps({k: [d[c]["primary"]] + d[c].get("fallbacks", [])
                  for k, c in (("agent", "model"), ("image", "imageModel"))}))
EOF
}

same() { python3 -c 'import json,sys; print(json.loads(sys.argv[1]) == json.loads(sys.argv[2]))' "$1" "$2"; }

# Validates the chains and turns them into one "openclaw config set" batch, so the file is
# written once and the gateway never sees half of a switch.
batch() {
  python3 - "$1" <<'EOF'
import json, sys
d = json.loads(sys.argv[1])
ops = []
for k, c in (("agent", "model"), ("image", "imageModel")):
    chain = d.get(k)
    if not chain or not all(isinstance(m, str) and "/" in m for m in chain):
        sys.exit(f"invalid chain for {k}: {chain!r}")
    ops += [{"path": f"agents.defaults.{c}.primary", "value": chain[0]},
            {"path": f"agents.defaults.{c}.fallbacks", "value": chain[1:]}]
print(json.dumps(ops))
EOF
}

apply() {
  local name="$1" json="$2" ops bak
  ops=$(batch "$json")
  if [ "$(same "$(current)" "$json")" = True ]; then
    echo "already on $name, nothing written"
    return
  fi
  openclaw config set --batch-json "$ops" --dry-run >/dev/null
  bak="$CFG.bak-$(date +%Y%m%d-%H%M%S)-profile-$name"
  cp -p "$CFG" "$bak"
  echo "backup: $bak"
  openclaw config set --batch-json "$ops" >/dev/null
  [ "$(same "$(current)" "$json")" = True ] || { echo "verification failed, restore $bak" >&2; exit 1; }
  echo "profile $name written"
  systemctl --user restart openclaw-gateway
  for _ in $(seq 30); do
    curl -s -o /dev/null -m 2 http://127.0.0.1:18889/health && { echo "gateway restarted"; return; }
    sleep 1
  done
  echo "gateway did not answer 30 s after the restart" >&2
  exit 1
}

case "${1:-status}" in
  status)
    cur=$(current)
    echo "$cur" | python3 -m json.tool
    for p in $PROFILES; do
      [ "$(same "$cur" "$(profile_json "$p")")" = True ] && { echo "profile: $p"; exit 0; }
    done
    echo "profile: (none of the built-in ones)"
    ;;
  list)
    for p in $PROFILES; do echo "== $p"; profile_json "$p" | python3 -m json.tool; done
    ;;
  apply)
    [ $# -eq 3 ] || { echo "usage: apply <profile> <base64-json>" >&2; exit 2; }
    [[ "$2" =~ ^[a-z-]+$ ]] || { echo "invalid profile name: $2" >&2; exit 2; }
    apply "$2" "$(echo "$3" | base64 -d)"
    ;;
  *)
    json=$(profile_json "$1") || { echo "unknown profile: $1 (use: $PROFILES)" >&2; exit 2; }
    apply "$1" "$json"
    ;;
esac
