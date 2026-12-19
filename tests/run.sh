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
# `mise config ls --json`   -> print the JSON fixture in $TMP/mise_config_ls.json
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
  config)
    if [[ "\${2:-}" == "ls" && "\${3:-}" == "--json" ]]; then
      cat "$TMP/mise_config_ls.json"
    fi
    ;;
esac
exit 0
EOF
chmod +x "$TMP/bin/mise"
export PATH="$TMP/bin:$PATH"
: > "$TMP/still_used"
echo '{}' > "$TMP/mise_ls.json"
echo '[]' > "$TMP/mise_config_ls.json"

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

out="$("$MG" sync --check)"
rc=$?
check "sync --check accepts clean others" "0" "$rc"
check_contains "sync --check reports clean others" "others is up to date (5 tools)" "$out"

cp "$MISE_GROUPS_DIR/others.toml" "$TMP/others.before-check"
echo 'bogus-tool = "latest"' >> "$MISE_GROUPS_DIR/others.toml"
out="$("$MG" sync --check)"
rc=$?
check "sync --check rejects stale others" "1" "$rc"
check "sync --check reports stale entries" 'others is stale: 0 added, 1 removed (run `mise-group sync`)' "$out"
grep -q '^bogus-tool = ' "$MISE_GROUPS_DIR/others.toml" && r=yes || r=no
check "sync --check does not write others" "yes" "$r"
mv "$TMP/others.before-check" "$MISE_GROUPS_DIR/others.toml"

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

# --- migrate --------------------------------------------------------------
# migrate removes duplicates only when an enabled group already manages the
# tool. It is a dry run unless --apply is given.
cat >> "$MISE_GROUPS_DIR/media.toml" <<'EOF'
diff-tool = "1.0.0"
option-tool = "latest"
EOF
"$MG" enable --no-install media others >/dev/null

cat > "$MISE_CONF_D/manual.toml" <<'EOF'
[tools]
diff-tool = "9.9.9"
option-tool = { version = "latest", allow_builds = ["demo"] }
manual-only = "latest"
new-tool = "1.2.3"
stale-tool = "latest"
tool-a = "latest"
EOF
cat > "$TMP/mise_config_ls.json" <<EOF
[
  {"path":"$MISE_CONF_D/manual.toml","tools":["diff-tool","option-tool","manual-only","new-tool","stale-tool","tool-a"]},
  {"path":"$MISE_CONF_D/media.toml","tools":["diff-tool","new-tool"]},
  {"path":"$MISE_CONF_D/others.toml","tools":["stale-tool"]},
  {"path":"/etc/mise/config.toml","tools":["new-tool"]}
]
EOF

before="$(cat "$MISE_CONF_D/manual.toml")"
out="$("$MG" migrate 2>"$TMP/migrate.err")"
err="$(cat "$TMP/migrate.err")"
check_contains "migrate dry run plans a managed tool" "would remove new-tool from $MISE_CONF_D/manual.toml (managed by media)" "$out"
check_contains "migrate dry run plans others tool" "would remove stale-tool from $MISE_CONF_D/manual.toml (managed by others)" "$out"
check_contains "migrate dry run reports count" "4 entries would be removed from 1 config files (dry run; use --apply)" "$out"
check_contains "migrate skips system config" "skipped new-tool in /etc/mise/config.toml (outside user config)" "$out"
check_contains "migrate warns about different pins" 'warning: diff-tool is "9.9.9" in '"$MISE_CONF_D"'/manual.toml but "1.0.0" in group media' "$err"
check_contains "migrate warns when inline options would be lost" 'warning: option-tool is { version = "latest", allow_builds = ["demo"] }' "$err"
check_not_contains "migrate ignores unmanaged tools" 'would remove manual-only' "$out"
check_not_contains "migrate ignores tools in disabled groups" 'would remove tool-a' "$out"
check "migrate dry run changes nothing" "$before" "$(cat "$MISE_CONF_D/manual.toml")"
compgen -G "$MISE_CONF_D/manual.toml.bak.*" >/dev/null && r=yes || r=no
check "migrate dry run makes no backup" "no" "$r"

out="$("$MG" migrate new-tool 2>/dev/null)"
check_contains "migrate can filter tools" "1 entries would be removed" "$out"
check_not_contains "migrate filter excludes other tools" 'would remove stale-tool' "$out"

out="$("$MG" migrate --apply 2>"$TMP/migrate-apply.err")"
check_contains "migrate apply removes new-tool" "removed new-tool from $MISE_CONF_D/manual.toml" "$out"
check_contains "migrate apply removes stale-tool" "removed stale-tool from $MISE_CONF_D/manual.toml" "$out"
check_contains "migrate apply reports count" "4 entries removed from 1 config files" "$out"
manual="$(cat "$MISE_CONF_D/manual.toml")"
check_not_contains "migrate removes duplicate new-tool" 'new-tool =' "$manual"
check_not_contains "migrate removes duplicate stale-tool" 'stale-tool =' "$manual"
check_not_contains "migrate removes differing pin" 'diff-tool =' "$manual"
check_not_contains "migrate removes differing inline table" 'option-tool =' "$manual"
check_contains "migrate keeps unmanaged tools" 'manual-only = "latest"' "$manual"
check_contains "migrate keeps tools in disabled groups" 'tool-a = "latest"' "$manual"
compgen -G "$MISE_CONF_D/manual.toml.bak.*" >/dev/null && r=yes || r=no
check "migrate apply writes a backup" "yes" "$r"
backup="$(ls "$MISE_CONF_D"/manual.toml.bak.* | head -1)"
check_contains "backup keeps the original entry" 'new-tool = "1.2.3"' "$(cat "$backup")"
check_contains "migrate does not edit the target group" 'diff-tool = "1.0.0"' "$(cat "$MISE_GROUPS_DIR/media.toml")"

out="$("$MG" migrate 2>/dev/null)"
check_contains "migrate is clean after applying" "nothing to migrate" "$out"

cat > "$TMP/manual-target.toml" <<'EOF'
[tools]
new-tool = "1.2.3"
linked-only = "latest"
EOF
ln -s "$TMP/manual-target.toml" "$MISE_CONF_D/linked.toml"
printf 'new-tool = "1.2.3"\n' >> "$MISE_CONF_D/manual.toml"
cat > "$TMP/mise_config_ls.json" <<EOF
[
  {"path":"$MISE_CONF_D/manual.toml","tools":["new-tool"]},
  {"path":"$MISE_CONF_D/linked.toml","tools":["new-tool","linked-only"]}
]
EOF
out="$("$MG" migrate --apply new-tool)"
check_contains "migrate apply accepts a tool filter" "removed new-tool from $MISE_CONF_D/linked.toml" "$out"
check_contains "migrate handles multiple files" "2 entries removed from 2 config files" "$out"
check_not_contains "migrate removes the tool from every user file" 'new-tool =' "$(cat "$MISE_CONF_D/manual.toml")"
check_not_contains "migrate edits a symlinked config target" 'new-tool =' "$(cat "$TMP/manual-target.toml")"
check_contains "migrate keeps other tools in symlinked target" 'linked-only = "latest"' "$(cat "$TMP/manual-target.toml")"
compgen -G "$TMP/manual-target.toml.bak.*" >/dev/null && r=yes || r=no
check "migrate backs up the symlink target" "yes" "$r"
[[ -L "$MISE_CONF_D/linked.toml" ]] && r=yes || r=no
check "migrate preserves the config symlink" "yes" "$r"

cat > "$MISE_GROUPS_DIR/broken.toml" <<'EOF'
[tools]
broken-tool = "latest"
EOF
ln -s "$MISE_GROUPS_DIR/missing.toml" "$MISE_CONF_D/broken.toml"
printf 'broken-tool = "latest"\n' >> "$MISE_CONF_D/manual.toml"
cat > "$TMP/mise_config_ls.json" <<EOF
[
  {"path":"$MISE_CONF_D/manual.toml","tools":["broken-tool"]}
]
EOF
out="$("$MG" migrate 2>"$TMP/migrate-broken.err")"
err="$(cat "$TMP/migrate-broken.err")"
check_contains "migrate warns about a dangling group link" "warning: ignoring broken because $MISE_CONF_D/broken.toml does not resolve to its group file" "$err"
check_not_contains "migrate ignores tools behind a dangling group link" 'would remove broken-tool' "$out"

mkdir -p "$TMP/home/.config/mise"
cat > "$TMP/home/.config/mise/config.toml" <<'EOF'
[tools]
new-tool = "1.2.3"
EOF
cat > "$TMP/mise_config_ls.json" <<EOF
[
  {"path":"$TMP/home/.config/mise/config.toml","tools":["new-tool"]}
]
EOF
out="$(HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home/.config" "$MG" migrate 2>/dev/null)"
check_contains "migrate accepts the home mise config" "would remove new-tool from $TMP/home/.config/mise/config.toml" "$out"

# --- doctor -----------------------------------------------------------------
# doctor is read-only and reports bad links, enabled version conflicts, stale
# others, and migration candidates with a non-zero exit.
DG="$TMP/dgroups"
DC="$TMP/dconf.d"
mkdir -p "$DG" "$DC"
cat > "$DG/others.toml" <<'EOF'
# Generated by mise-group sync. Move tools with `mise-group assign`.
[tools]
EOF
echo '{}' > "$TMP/mise_ls.json"
echo '[]' > "$TMP/mise_config_ls.json"

doctor_run() {
  rm -f "$TMP/doctor.err"
  out="$(MISE_GROUPS_DIR="$DG" MISE_CONF_D="$DC" "$MG" doctor 2>"$TMP/doctor.err")"
  rc=$?
  err="$(cat "$TMP/doctor.err")"
}

doctor_run
check "doctor accepts a clean setup" "0" "$rc"
check "doctor clean output" "no issues found" "$out"

cat > "$TMP/mise_ls.json" <<'EOF'
{
  "doctor-tool": [
    {"requested_version": "latest", "active": true, "installed": true}
  ]
}
EOF
doctor_run
check "doctor rejects stale others" "1" "$rc"
check_contains "doctor reports stale others" '[others] stale: 1 added, 0 removed (run `mise-group sync`)' "$out"
echo '{}' > "$TMP/mise_ls.json"

cat > "$DG/broken.toml" <<'EOF'
[tools]
broken-tool = "latest"
EOF
ln -s "$DG/missing.toml" "$DC/broken.toml"
doctor_run
check_contains "doctor reports a dangling group link" "[link] broken: $DC/broken.toml does not resolve to its group file" "$out"
check_not_contains "doctor does not warn about disabled groups" '[link] others' "$out"

cat > "$DG/aaa.toml" <<'EOF'
[tools]
jq = "1.8.0"
EOF
cat > "$DG/zzz.toml" <<'EOF'
[tools]
jq = "1.7.1"
EOF
ln -s "$DG/aaa.toml" "$DC/aaa.toml"
ln -s "$DG/zzz.toml" "$DC/zzz.toml"
doctor_run
check_contains "doctor reports enabled version conflicts" '[conflict] jq is pinned by aaa (1.8.0) and zzz (1.7.1); zzz wins (last file in conf.d)' "$out"

cat > "$DC/manual.toml" <<'EOF'
[tools]
jq = "1.8.0"
EOF
cat > "$TMP/mise_config_ls.json" <<EOF
[
  {"path":"$DC/manual.toml","tools":["jq"]}
]
EOF
doctor_run
check_contains "doctor reports migration candidates" '[migrate] 1 duplicate entry can be removed from 1 config file (run `mise-group migrate`)' "$out"
check_contains "doctor counts all findings" '3 issues found' "$out"
check_contains "doctor leaves manual config alone" 'jq = "1.8.0"' "$(cat "$DC/manual.toml")"
check "doctor does not print warnings for its own checks" '' "$err"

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
