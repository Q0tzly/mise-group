#!/bin/bash
# Tests for the mise-group binary (built from cmd/mise-group). Uses a stub
# `mise` on PATH; the real mise and the real ~/.config/mise are never
# touched (MISE_GROUPS_DIR / MISE_CONF_D point at a temp dir).
# Run: tests/run.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
MG="$TMP/mise-group"
(cd "$ROOT" && go build -o "$MG" ./cmd/mise-group) || { echo "build failed" >&2; exit 1; }

export MISE_GROUPS_DIR="$TMP/groups"
export MISE_CONF_D="$TMP/conf.d"
mkdir -p "$MISE_GROUPS_DIR" "$MISE_CONF_D" "$TMP/bin"

# --- stub mise -----------------------------------------------------------
# `mise install`            -> log the call
# `mise ls --json`          -> print the JSON fixture in $TMP/mise_ls.json
# `mise ls --json <tool>`   -> print a "source" for tools listed (one per
#                              line) in $TMP/still_used, {} otherwise
# `mise uninstall --all <t>`-> log the tool name
cat > "$TMP/bin/mise" <<EOF
#!/bin/bash
case "\$1" in
  install) echo install >> "$TMP/mise.log" ;;
  ls)
    tool="\${3:-}"
    if [[ -z "\$tool" ]]; then
      cat "$TMP/mise_ls.json"
    elif grep -qx "\$tool" "$TMP/still_used" 2>/dev/null; then
      echo '{"source":{"type":"mise.toml","path":"other.toml"}}'
    else
      echo '{}'
    fi
    ;;
  uninstall) echo "\${3:-}" >> "$TMP/uninstalled.log" ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/mise"
export PATH="$TMP/bin:$PATH"
: > "$TMP/still_used"
echo '{}' > "$TMP/mise_ls.json"

# --- fixtures ------------------------------------------------------------
cat > "$MISE_GROUPS_DIR/alpha.toml" <<'EOF'
[tools]
tool-a = "latest"
shared = "latest"
EOF
cat > "$MISE_GROUPS_DIR/beta.toml" <<'EOF'
[tools]
tool-b = "latest"
"cargo:some-crate" = "latest"
EOF

pass=0 fail=0
check() { # check <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    pass=$((pass+1)); echo "ok - $1"
  else
    fail=$((fail+1)); echo "FAIL - $1" >&2
    echo "  expected: $2" >&2; echo "  actual:   $3" >&2
  fi
}
check_contains() { # check_contains <name> <needle> <haystack>
  case "$3" in
    *"$2"*) pass=$((pass+1)); echo "ok - $1" ;;
    *) fail=$((fail+1)); echo "FAIL - $1: missing [$2] in [$3]" >&2 ;;
  esac
}

check_not_contains() { # check_not_contains <name> <needle> <haystack>
  case "$3" in
    *"$2"*) fail=$((fail+1)); echo "FAIL - $1: unexpected [$2] in [$3]" >&2 ;;
    *) pass=$((pass+1)); echo "ok - $1" ;;
  esac
}

# names
check "names" "alpha beta" "$("$MG" names | tr '\n' ' ' | sed 's/ $//')"

# list shows both as disabled, with parsed tool names (quotes stripped)
out="$("$MG" list)"
check_contains "list alpha disabled" "[ ] alpha" "$out"
check_contains "list parses quoted tool" "cargo:some-crate" "$out"

# enable --no-install links but does not call mise install
out="$("$MG" enable --no-install alpha)"
check_contains "enable says enabled" "enabled alpha" "$out"
[[ -L "$MISE_CONF_D/alpha.toml" ]] && r=yes || r=no
check "enable creates conf.d link" "yes" "$r"
[[ -f "$TMP/mise.log" ]] && r=yes || r=no
check "enable --no-install skips install" "no" "$r"
out="$("$MG" list)"
check_contains "list alpha enabled" "[x] alpha" "$out"

# enable (with install) calls mise install once
"$MG" enable beta >/dev/null
check "enable calls mise install" "install" "$(cat "$TMP/mise.log")"

# unknown group: fails and changes nothing (validate-all-first)
"$MG" enable --no-install alpha nope 2>/dev/null && r=ok || r=error
check "enable unknown group fails" "error" "$r"

# disable: tools still used elsewhere are kept, the rest are uninstalled
echo "shared" > "$TMP/still_used"
out="$("$MG" disable alpha)"
check_contains "disable keeps shared tool" "keep shared" "$out"
check_contains "disable removes own tool" "removed tool-a" "$out"
check "uninstalled is tool-a only" "tool-a" "$(cat "$TMP/uninstalled.log")"
[[ -L "$MISE_CONF_D/alpha.toml" ]] && r=yes || r=no
check "disable removes conf.d link" "no" "$r"

# missing groups directory is a clear error, not a silent empty list
out="$(MISE_GROUPS_DIR="$TMP/nonexistent" "$MG" list 2>&1)" && r=ok || r=error
check "missing groups dir fails" "error" "$r"
check_contains "missing groups dir message" "no groups directory" "$out"

# version command works (value is "dev" outside release builds)
check_contains "version" "mise-group " "$("$MG" version)"

# --- sync / create / assign ----------------------------------------------
# sync builds others from every tool in `mise ls --json` that is not already
# cataloged in another group. Existing mise config files are never edited.
cat > "$TMP/mise_ls.json" <<'EOF'
{
  "tool-a": [
    {"requested_version": "latest", "active": true, "installed": true}
  ],
  "new-tool": [
    {"requested_version": "0.9.0", "active": false, "installed": true},
    {"requested_version": "1.2.3", "active": true, "installed": true}
  ],
  "cargo:new-crate": [
    {"version": "0.13.2", "active": false, "installed": true}
  ],
  "stale-tool": [
    {"version": "0.1.0", "active": false, "installed": true}
  ],
  "multi-a": [
    {"requested_version": "1.0.0", "active": true, "installed": true}
  ],
  "multi-b": [
    {"version": "2.0.0", "active": false, "installed": true}
  ]
}
EOF

out="$("$MG" sync)"
check "sync reports five ungrouped tools" "synced others (5 tools, 5 added, 0 removed)" "$out"
others="$(cat "$MISE_GROUPS_DIR/others.toml")"
check_not_contains "sync skips tools already in groups" 'tool-a =' "$others"
check_contains "sync keeps requested version" 'new-tool = "1.2.3"' "$others"
check_contains "sync quotes backend tool keys" '"cargo:new-crate" = "latest"' "$others"
check_contains "sync adopts installed-only tools as latest" 'stale-tool = "latest"' "$others"

out="$("$MG" create media)"
check "create prints group" "created media" "$out"
check "create writes an empty tools table" "[tools]" "$(cat "$MISE_GROUPS_DIR/media.toml")"
"$MG" create media >/dev/null 2>&1 && r=ok || r=error
check "create rejects an existing group" "error" "$r"

out="$("$MG" assign --to media new-tool)"
check "assign prints destination" "assigned new-tool to media" "$out"
media="$(cat "$MISE_GROUPS_DIR/media.toml")"
others="$(cat "$MISE_GROUPS_DIR/others.toml")"
check_contains "assign copies the version" 'new-tool = "1.2.3"' "$media"
check_not_contains "assign removes the tool from others" 'new-tool =' "$others"

"$MG" assign --to media 'cargo:new-crate' >/dev/null
media="$(cat "$MISE_GROUPS_DIR/media.toml")"
check_contains "assign preserves quoted backend tool keys" '"cargo:new-crate" = "latest"' "$media"

out="$("$MG" assign --to media multi-a multi-b)"
check_contains "assign handles multiple tools" 'assigned multi-b to media' "$out"
media="$(cat "$MISE_GROUPS_DIR/media.toml")"
others="$(cat "$MISE_GROUPS_DIR/others.toml")"
check_contains "multi assign keeps the first version" 'multi-a = "1.0.0"' "$media"
check_contains "multi assign adopts installed-only as latest" 'multi-b = "latest"' "$media"
check_not_contains "multi assign removes tools from others" 'multi-a =' "$others"

r=ok
"$MG" assign --to media multi-a >/dev/null || r=error
check "assign to the current group is idempotent" "ok" "$r"
"$MG" assign media multi-a >/dev/null 2>&1 && r=ok || r=error
check "assign requires --to" "error" "$r"

cat > "$MISE_GROUPS_DIR/commented.toml" <<'EOF'
# Group files may annotate the tools table.
[ tools ] # primary tools
EOF
"$MG" assign --to commented tool-b >/dev/null
commented="$(cat "$MISE_GROUPS_DIR/commented.toml")"
beta="$(cat "$MISE_GROUPS_DIR/beta.toml")"
check "assign does not duplicate the tools header" "1" "$(printf '%s\n' "$commented" | grep -c '^[[:space:]]*\[[[:space:]]*tools[[:space:]]*\]')"
check_contains "assign writes under a commented tools header" 'tool-b = "latest"' "$commented"
check_not_contains "assign removes the tool from beta" 'tool-b' "$beta"

cat > "$MISE_GROUPS_DIR/gamma.toml" <<'EOF'
[tools]
"table-tool" = { version = "2.0.0", os = ["linux"] }
EOF
"$MG" assign --to media table-tool >/dev/null
media="$(cat "$MISE_GROUPS_DIR/media.toml")"
gamma="$(cat "$MISE_GROUPS_DIR/gamma.toml")"
check_contains "assign preserves inline table values" 'table-tool = { version = "2.0.0", os = ["linux"] }' "$media"
check_not_contains "assign removes tools from their old group" 'table-tool' "$gamma"

before="$media"
"$MG" assign --to media nope >/dev/null 2>&1 && r=ok || r=error
check "assign unknown tool fails" "error" "$r"
check "assign unknown tool changes nothing" "$before" "$(cat "$MISE_GROUPS_DIR/media.toml")"

"$MG" assign --to ../escape new-tool >/dev/null 2>&1 && r=ok || r=error
check "assign rejects path-like group names" "error" "$r"

out="$("$MG" sync)"
others="$(cat "$MISE_GROUPS_DIR/others.toml")"
check_contains "sync keeps remaining ungrouped tool" 'stale-tool = "latest"' "$others"
check_not_contains "sync does not resurrect assigned tools" 'new-tool =' "$others"

[[ -L "$MISE_CONF_D/beta.toml" ]] && r=yes || r=no
check "sync and assign leave conf.d links alone" "yes" "$r"

# --- enable-time version conflicts ---------------------------------------
# Separate groups dir and conf.d so the fixtures above stay as they are.
CG="$TMP/cgroups"
CC="$TMP/cconf.d"
mkdir -p "$CG"
cat > "$CG/aaa.toml" <<'EOF'
[tools]
jq = "1.8.0"
EOF
cat > "$CG/zzz.toml" <<'EOF'
[tools]
jq = "1.7.1"
EOF
cat > "$CG/twin.toml" <<'EOF'
[tools]
jq = "1.8.0"
EOF
cat > "$CG/tbl.toml" <<'EOF'
[tools]
"jq" = { version = "1.7.1", os = ["linux"] }
EOF
cat > "$CG/other.toml" <<'EOF'
[tools]
tool-x = "1"
EOF
cat > "$CG/bbb.toml" <<'EOF'
[tools]
jq = "1.9.0"
EOF

# conf_run <args...>: run mise-group against the conflict fixtures.
# Sets out (stdout), err (stderr), rc.
conf_run() {
  rm -f "$TMP/err"
  out="$(MISE_GROUPS_DIR="$CG" MISE_CONF_D="$CC" "$MG" "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
}
reset_conf() { rm -rf "$CC"; }

# conflict with an already enabled group: warned, enable still succeeds
reset_conf
conf_run enable --no-install aaa
conf_run enable --no-install zzz
check "conflict enable succeeds" "0" "$rc"
check "conflict enable still links" "yes" "$([[ -L "$CC/zzz.toml" ]] && echo yes || echo no)"
check_contains "conflict enable says enabled" "enabled zzz" "$out"
check "conflict warning line" \
  "warning: jq is pinned by aaa (1.8.0) and zzz (1.7.1); zzz wins (last file in conf.d)" "$err"

# same version on both sides: no warning
reset_conf
conf_run enable --no-install aaa
conf_run enable --no-install twin
check "same version succeeds" "0" "$rc"
check "same version no warning" "" "$err"

# two groups enabled together conflict with each other
reset_conf
conf_run enable --no-install aaa zzz
check "simultaneous enable succeeds" "0" "$rc"
check "simultaneous conflict warning" \
  "warning: jq is pinned by aaa (1.8.0) and zzz (1.7.1); zzz wins (last file in conf.d)" "$err"

# inline table form is compared by its version key
reset_conf
conf_run enable --no-install aaa
conf_run enable --no-install tbl
check "table form warning" \
  "warning: jq is pinned by aaa (1.8.0) and tbl (1.7.1); tbl wins (last file in conf.d)" "$err"

# no shared tool: no warning
reset_conf
conf_run enable --no-install aaa
conf_run enable --no-install other
check "no conflict no warning" "" "$err"

# two groups enabled earlier are not compared by a later enable
reset_conf
conf_run enable --no-install aaa
conf_run enable --no-install zzz
conf_run enable --no-install other
check "existing conflict not re-reported" "" "$err"

# three groups: each differing pin gets its own line against the winner
reset_conf
conf_run enable --no-install aaa
conf_run enable --no-install bbb zzz
check "three groups: one line per differing pin" "2" "$(grep -c '^warning: ' "$TMP/err")"
check_contains "three groups: aaa vs winner" \
  "warning: jq is pinned by aaa (1.8.0) and zzz (1.7.1); zzz wins" "$err"
check_contains "three groups: bbb vs winner" \
  "warning: jq is pinned by bbb (1.9.0) and zzz (1.7.1); zzz wins" "$err"

echo "---"
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
