// Command mise-group enables and disables groups of mise tools.
//
// A group is a TOML file of [tools] in the groups directory. A group is
// enabled when ~/.config/mise/conf.d/<name>.toml links to its file, so the
// enabled set needs no state file of its own: files that are only listed
// in the groups directory are a catalog of tools you may install later,
// and nothing is installed until a group is enabled. The one generated
// file is others.toml, rebuilt by sync as a catch-all for uncataloged tools.
//
// Groups directory resolution, first match wins:
//  1. $MISE_GROUPS_DIR
//  2. <exe>/../../mise/groups (legacy layout, groups kept inside a dotfiles repo)
//  3. ~/.config/mise/groups
//
// The conf.d directory can be overridden with $MISE_CONF_D.
//
// Standard library only, on purpose: the whole tool is symlink management
// plus calling mise, and a zero-dependency static binary stays trivial to
// cross-compile for every target.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// version is set at release time with -ldflags "-X main.version=vX.Y.Z".
var version = "dev"

var (
	groupsDir string
	confD     string
)

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	home, err := os.UserHomeDir()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	resolveDirs(home)
	// mise also reads ./mise/config.toml as a project config, so never
	// run mise from a repo directory.
	_ = os.Chdir(home)

	if len(args) == 0 {
		usage()
		return 1
	}
	switch args[0] {
	case "list":
		if !requireGroupsDir() {
			return 1
		}
		return cmdList()
	case "enable":
		if !requireGroupsDir() {
			return 1
		}
		return cmdEnable(args[1:])
	case "disable":
		if !requireGroupsDir() {
			return 1
		}
		return cmdDisable(args[1:])
	case "sync":
		if !requireGroupsDir() {
			return 1
		}
		return cmdSync(args[1:])
	case "create":
		if !requireGroupsDir() {
			return 1
		}
		return cmdCreate(args[1:])
	case "assign":
		if !requireGroupsDir() {
			return 1
		}
		return cmdAssign(args[1:])
	case "migrate":
		if !requireGroupsDir() {
			return 1
		}
		return cmdMigrate(args[1:])
	case "doctor":
		if !requireGroupsDir() {
			return 1
		}
		return cmdDoctor(args[1:])
	case "names":
		if !requireGroupsDir() {
			return 1
		}
		for _, g := range allGroups() {
			fmt.Println(g)
		}
		return 0
	case "version", "--version":
		fmt.Printf("mise-group %s\n", version)
		return 0
	default:
		usage()
		return 1
	}
}

func resolveDirs(home string) {
	if v := os.Getenv("MISE_GROUPS_DIR"); v != "" {
		groupsDir = v
	} else if legacy := legacyGroupsDir(); legacy != "" {
		groupsDir = legacy
	} else {
		groupsDir = filepath.Join(home, ".config", "mise", "groups")
	}
	if v := os.Getenv("MISE_CONF_D"); v != "" {
		confD = v
	} else {
		confD = filepath.Join(home, ".config", "mise", "conf.d")
	}
}

// legacyGroupsDir supports the layout where the tool lived inside a
// dotfiles repo as scripts/mise-group (later bin/mise-group), with the
// group files in <repo>/mise/groups next to it.
func legacyGroupsDir() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	if resolved, err := filepath.EvalSymlinks(exe); err == nil {
		exe = resolved
	}
	root := filepath.Dir(filepath.Dir(exe)) // <root>/bin/<exe>
	candidate := filepath.Join(root, "mise", "groups")
	if st, err := os.Stat(candidate); err == nil && st.IsDir() {
		return candidate
	}
	return ""
}

func usage() {
	fmt.Printf(`usage: mise-group list
       mise-group enable [--no-install] <group>...
       mise-group disable <group>...
       mise-group sync [--check]
       mise-group create <group>...
       mise-group assign --to <group> <tool>...
       mise-group migrate [--dry-run|--apply] [tool]...
       mise-group doctor
       mise-group names
       mise-group version

Groups are TOML files in %s
(set MISE_GROUPS_DIR to use another directory).
sync regenerates the catch-all "others" group from tools mise knows
that are not in any other group; it never edits existing mise config files.
migrate is a dry run unless --apply is given; it removes duplicates from
hand-written user config only when an enabled group already manages them.
doctor checks links, version conflicts, others freshness, and duplicates.
`, groupsDir)
}

func requireGroupsDir() bool {
	if st, err := os.Stat(groupsDir); err != nil || !st.IsDir() {
		fmt.Fprintf(os.Stderr, "no groups directory: %s\n", groupsDir)
		fmt.Fprintln(os.Stderr, "create it and put <group>.toml files there, or set MISE_GROUPS_DIR.")
		return false
	}
	return true
}

func groupFile(name string) (string, bool) {
	if !validGroupName(name) {
		fmt.Fprintf(os.Stderr, "invalid group name: %s\n", name)
		return "", false
	}
	f := filepath.Join(groupsDir, name+".toml")
	if st, err := os.Stat(f); err != nil || st.IsDir() {
		fmt.Fprintf(os.Stderr, "unknown group: %s (see: mise-group list)\n", name)
		return "", false
	}
	return f, true
}

func isEnabled(name string) bool {
	_, err := os.Lstat(filepath.Join(confD, name+".toml"))
	return err == nil
}

// allGroups returns the group names in filename order, like a shell glob.
func allGroups() []string {
	entries, err := os.ReadDir(groupsDir)
	if err != nil {
		return nil
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".toml") {
			continue
		}
		names = append(names, strings.TrimSuffix(e.Name(), ".toml"))
	}
	sort.Strings(names)
	return names
}

var keyRe = regexp.MustCompile(`^("[^"]+"|[A-Za-z0-9_.:@\/-]+)\s*=`)

var toolsHeaderRe = regexp.MustCompile(`^\[\s*tools\s*\]\s*(?:#.*)?$`)

func isToolsHeader(trimmed string) bool {
	return toolsHeaderRe.MatchString(trimmed)
}

var (
	stringValueRe  = regexp.MustCompile(`^"([^"]*)"`)
	tableVersionRe = regexp.MustCompile(`\bversion\s*=\s*"([^"]*)"`)
)

type toolPin struct {
	tool    string
	version string // empty when the value has no comparable version
}

type toolEntry struct {
	tool    string
	version string // empty when the value has no comparable version
	value   string // raw TOML value, preserved when moving entries between groups
}

func parseToolLine(trimmed string) (toolEntry, bool) {
	m := keyRe.FindStringSubmatch(trimmed)
	if m == nil {
		return toolEntry{}, false
	}
	value := strings.TrimSpace(trimmed[len(m[0]):])
	tool := strings.Trim(m[1], `"`)
	return toolEntry{tool: tool, version: pinVersion(value), value: value}, true
}

// toolEntriesOfStrict returns the [tools] entries of a group file, in file order.
// Values may be strings ("latest") or inline tables ({ version = ... }).
func toolEntriesOfStrict(path string) ([]toolEntry, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var entries []toolEntry
	inTools := false
	for _, line := range strings.Split(string(data), "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "[") {
			inTools = isToolsHeader(trimmed)
			continue
		}
		if !inTools || trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if entry, ok := parseToolLine(trimmed); ok {
			entries = append(entries, entry)
		}
	}
	return entries, nil
}

// toolEntriesOf returns entries for legacy read-only paths that historically
// treated missing or unreadable group files as empty.
func toolEntriesOf(path string) []toolEntry {
	entries, _ := toolEntriesOfStrict(path)
	return entries
}

// toolPinsOf returns the [tools] entries of a group file, in file order.
func toolPinsOf(path string) []toolPin {
	var pins []toolPin
	for _, entry := range toolEntriesOf(path) {
		pins = append(pins, toolPin{tool: entry.tool, version: entry.version})
	}
	return pins
}

func pinVersion(value string) string {
	if m := stringValueRe.FindStringSubmatch(value); m != nil {
		return m[1]
	}
	if strings.HasPrefix(value, "{") {
		if m := tableVersionRe.FindStringSubmatch(value); m != nil {
			return m[1]
		}
	}
	return ""
}

// toolsOf returns the tool names declared under [tools], in file order.
func toolsOf(path string) []string {
	var tools []string
	for _, p := range toolPinsOf(path) {
		tools = append(tools, p.tool)
	}
	return tools
}

const othersGroup = "others"

var (
	bareKeyRe   = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	groupNameRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]*$`)
)

func validGroupName(name string) bool {
	return groupNameRe.MatchString(name) && !strings.HasSuffix(name, ".") && !strings.Contains(name, "..")
}

func tomlString(value string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range value {
		switch r {
		case '\\', '"':
			b.WriteByte('\\')
			b.WriteRune(r)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			b.WriteRune(r)
		}
	}
	b.WriteByte('"')
	return b.String()
}

func tomlKey(tool string) string {
	if bareKeyRe.MatchString(tool) {
		return tool
	}
	return tomlString(tool)
}

func formatToolEntry(tool, value string) string {
	if strings.TrimSpace(value) == "" {
		value = tomlString("latest")
	}
	return tomlKey(tool) + " = " + value
}

func readLines(path string) ([]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	text := strings.TrimSuffix(string(data), "\n")
	if text == "" {
		return []string{}, nil
	}
	return strings.Split(text, "\n"), nil
}

func writeLines(path string, lines []string) error {
	text := strings.Join(lines, "\n")
	if len(lines) > 0 {
		text += "\n"
	}
	return os.WriteFile(path, []byte(text), 0o644)
}

func findToolsSection(lines []string) (start, end int) {
	start = -1
	end = len(lines)
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if !strings.HasPrefix(trimmed, "[") {
			continue
		}
		if start == -1 {
			if isToolsHeader(trimmed) {
				start = i
			}
			continue
		}
		end = i
		break
	}
	return start, end
}

func removeToolFromLines(lines []string, tool string) []string {
	start, end := findToolsSection(lines)
	if start == -1 {
		return lines
	}
	out := make([]string, 0, len(lines))
	out = append(out, lines[:start+1]...)
	for _, line := range lines[start+1 : end] {
		if entry, ok := parseToolLine(strings.TrimSpace(line)); ok && entry.tool == tool {
			continue
		}
		out = append(out, line)
	}
	out = append(out, lines[end:]...)
	return out
}

func equalLines(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func removeToolFromFile(path, tool string) error {
	lines, err := readLines(path)
	if err != nil {
		return err
	}
	without := removeToolFromLines(lines, tool)
	if equalLines(lines, without) {
		return nil
	}
	return writeLines(path, without)
}

func upsertToolToFile(path string, entry toolEntry) error {
	lines, err := readLines(path)
	if err != nil {
		return err
	}
	line := formatToolEntry(entry.tool, entry.value)
	start, end := findToolsSection(lines)
	if start == -1 {
		if len(lines) > 0 && strings.TrimSpace(lines[len(lines)-1]) != "" {
			lines = append(lines, "")
		}
		lines = append(lines, "[tools]", line)
		return writeLines(path, lines)
	}

	replaced := false
	for i := start + 1; i < end; i++ {
		if existing, ok := parseToolLine(strings.TrimSpace(lines[i])); ok && existing.tool == entry.tool {
			lines[i] = line
			replaced = true
			break
		}
	}
	if !replaced {
		insert := end
		for insert > start+1 && strings.TrimSpace(lines[insert-1]) == "" {
			insert--
		}
		lines = append(lines, "")
		copy(lines[insert+1:], lines[insert:])
		lines[insert] = line
	}
	return writeLines(path, lines)
}

type miseToolVersion struct {
	RequestedVersion string `json:"requested_version"`
	Active           bool   `json:"active"`
}

// miseToolSpecs returns every tool mise knows, using the requested version
// when there is one and "latest" for tools that are only installed.
func miseToolSpecs() (map[string]string, error) {
	out, err := exec.Command("mise", "ls", "--json").Output()
	if err != nil {
		return nil, err
	}
	var versions map[string][]miseToolVersion
	if err := json.Unmarshal(out, &versions); err != nil {
		return nil, err
	}
	specs := make(map[string]string, len(versions))
	for tool, installs := range versions {
		spec := ""
		fallback := ""
		for _, install := range installs {
			if install.RequestedVersion == "" {
				continue
			}
			if fallback == "" {
				fallback = install.RequestedVersion
			}
			if install.Active {
				spec = install.RequestedVersion
				break
			}
		}
		if spec == "" {
			spec = fallback
		}
		if spec == "" {
			spec = "latest"
		}
		specs[tool] = spec
	}
	return specs, nil
}

type syncState struct {
	tools   []string
	lines   []string
	added   int
	removed int
}

func buildSyncState() (syncState, error) {
	specs, err := miseToolSpecs()
	if err != nil {
		return syncState{}, fmt.Errorf("mise ls --json: %w", err)
	}

	cataloged := make(map[string]bool)
	for _, group := range allGroups() {
		if group == othersGroup {
			continue
		}
		path := filepath.Join(groupsDir, group+".toml")
		entries, err := toolEntriesOfStrict(path)
		if err != nil {
			return syncState{}, fmt.Errorf("%s: %w", path, err)
		}
		for _, entry := range entries {
			cataloged[entry.tool] = true
		}
	}

	var tools []string
	for tool := range specs {
		if !cataloged[tool] {
			tools = append(tools, tool)
		}
	}
	sort.Strings(tools)

	othersPath := filepath.Join(groupsDir, othersGroup+".toml")
	previous := make(map[string]bool)
	if entries, err := toolEntriesOfStrict(othersPath); err == nil {
		for _, entry := range entries {
			previous[entry.tool] = true
		}
	} else if !os.IsNotExist(err) {
		return syncState{}, fmt.Errorf("%s: %w", othersPath, err)
	}
	current := make(map[string]bool, len(tools))
	lines := []string{
		"# Generated by mise-group sync. Move tools with `mise-group assign`.",
		"[tools]",
	}
	if len(tools) > 0 {
		lines = append(lines, "")
	}
	for _, tool := range tools {
		current[tool] = true
		lines = append(lines, formatToolEntry(tool, tomlString(specs[tool])))
	}

	state := syncState{tools: tools, lines: lines}
	for tool := range current {
		if !previous[tool] {
			state.added++
		}
	}
	for tool := range previous {
		if !current[tool] {
			state.removed++
		}
	}
	return state, nil
}

func othersUpToDate(lines []string) (bool, error) {
	existing, err := readLines(filepath.Join(groupsDir, othersGroup+".toml"))
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return equalLines(existing, lines), nil
}

func cmdSync(args []string) int {
	checkOnly := false
	if len(args) == 1 && args[0] == "--check" {
		checkOnly = true
	} else if len(args) != 0 {
		usage()
		return 1
	}

	state, err := buildSyncState()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	othersPath := filepath.Join(groupsDir, othersGroup+".toml")
	if checkOnly {
		upToDate, err := othersUpToDate(state.lines)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", othersPath, err)
			return 1
		}
		if upToDate {
			fmt.Printf("others is up to date (%d tools)\n", len(state.tools))
			return 0
		}
		fmt.Printf("others is stale: %d added, %d removed (run `mise-group sync`)\n", state.added, state.removed)
		return 1
	}

	if err := writeLines(othersPath, state.lines); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	fmt.Printf("synced others (%d tools, %d added, %d removed)\n", len(state.tools), state.added, state.removed)
	return 0
}

func cmdCreate(args []string) int {
	if len(args) == 0 {
		usage()
		return 1
	}
	for _, name := range args {
		if !validGroupName(name) {
			fmt.Fprintf(os.Stderr, "invalid group name: %s\n", name)
			return 1
		}
		path := filepath.Join(groupsDir, name+".toml")
		if _, err := os.Stat(path); err == nil {
			fmt.Fprintf(os.Stderr, "group already exists: %s\n", name)
			return 1
		} else if !os.IsNotExist(err) {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
	}
	for _, name := range args {
		path := filepath.Join(groupsDir, name+".toml")
		if err := writeLines(path, []string{"[tools]"}); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		fmt.Printf("created %s\n", name)
	}
	return 0
}

func cmdAssign(args []string) int {
	if len(args) < 3 || args[0] != "--to" {
		fmt.Fprintln(os.Stderr, "usage: mise-group assign --to <group> <tool>...")
		return 1
	}
	target := args[1]
	targetFile, ok := groupFile(target)
	if !ok {
		return 1
	}
	if target == othersGroup {
		fmt.Fprintln(os.Stderr, "warning: others is regenerated by mise-group sync")
	}

	seen := make(map[string]bool)
	var tools []string
	for _, tool := range args[2:] {
		if !seen[tool] {
			seen[tool] = true
			tools = append(tools, tool)
		}
	}

	catalog := make(map[string]toolEntry)
	for _, group := range allGroups() {
		path := filepath.Join(groupsDir, group+".toml")
		entries, err := toolEntriesOfStrict(path)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", path, err)
			return 1
		}
		for _, entry := range entries {
			if _, exists := catalog[entry.tool]; !exists {
				catalog[entry.tool] = entry
			}
		}
	}

	var specs map[string]string
	entries := make([]toolEntry, 0, len(tools))
	var missing []string
	for _, tool := range tools {
		if entry, exists := catalog[tool]; exists {
			entries = append(entries, entry)
			continue
		}
		if specs == nil {
			var err error
			specs, err = miseToolSpecs()
			if err != nil {
				fmt.Fprintf(os.Stderr, "mise ls --json: %v\n", err)
				return 1
			}
		}
		if spec, exists := specs[tool]; exists {
			entries = append(entries, toolEntry{tool: tool, version: spec, value: tomlString(spec)})
			continue
		}
		missing = append(missing, tool)
	}
	if len(missing) > 0 {
		for _, tool := range missing {
			fmt.Fprintf(os.Stderr, "unknown tool: %s (not in any group or mise ls)\n", tool)
		}
		return 1
	}

	groups := allGroups()
	for _, entry := range entries {
		if err := upsertToolToFile(targetFile, entry); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		for _, group := range groups {
			if group == target {
				continue
			}
			if err := removeToolFromFile(filepath.Join(groupsDir, group+".toml"), entry.tool); err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
		}
		fmt.Printf("assigned %s to %s\n", entry.tool, target)
	}
	return 0
}

func cmdList() int {
	for _, g := range allGroups() {
		mark := "[ ]"
		if isEnabled(g) {
			mark = "[x]"
		}
		tools := toolsOf(filepath.Join(groupsDir, g+".toml"))
		joined := ""
		if len(tools) > 0 {
			joined = strings.Join(tools, " ") + " "
		}
		fmt.Printf("%s %-12s %s\n", mark, g, joined)
	}
	return 0
}

func cmdEnable(args []string) int {
	install := true
	if len(args) > 0 && args[0] == "--no-install" {
		install = false
		args = args[1:]
	}
	if len(args) == 0 {
		usage()
		return 1
	}
	// Validate all groups before touching anything.
	files := make(map[string]string, len(args))
	for _, g := range args {
		f, ok := groupFile(g)
		if !ok {
			return 1
		}
		files[g] = f
	}
	if err := os.MkdirAll(confD, 0o755); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	for _, g := range args {
		link := filepath.Join(confD, g+".toml")
		_ = os.Remove(link) // ln -sfn: replace whatever was there
		if err := os.Symlink(files[g], link); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		fmt.Printf("enabled %s\n", g)
	}
	warnConflicts(args)
	if install {
		cmd := exec.Command("mise", "install", "--yes")
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		cmd.Stdin = os.Stdin
		if err := cmd.Run(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
	}
	return 0
}

type groupPin struct {
	group   string
	version string
}

// warnConflicts reports, on stderr, each tool that enabled groups pin to
// different versions. mise lets the file last in conf.d win, so the winner
// is the last group in file-name order. A pair is reported only when one
// side is in newly, because conflicts among groups that were already
// enabled predate this call.
func warnConflicts(newly []string) {
	isNew := make(map[string]bool, len(newly))
	for _, g := range newly {
		isNew[g] = true
	}

	var enabled []string
	for _, g := range allGroups() {
		if isEnabled(g) {
			enabled = append(enabled, g)
		}
	}
	sort.Slice(enabled, func(i, j int) bool {
		return enabled[i]+".toml" < enabled[j]+".toml"
	})

	pins := make(map[string][]groupPin)
	for _, g := range enabled {
		for _, p := range toolPinsOf(filepath.Join(groupsDir, g+".toml")) {
			if p.version != "" {
				pins[p.tool] = append(pins[p.tool], groupPin{group: g, version: p.version})
			}
		}
	}

	tools := make([]string, 0, len(pins))
	for t := range pins {
		tools = append(tools, t)
	}
	sort.Strings(tools)
	for _, t := range tools {
		ps := pins[t]
		win := ps[len(ps)-1]
		for _, p := range ps[:len(ps)-1] {
			if p.version == win.version || (!isNew[p.group] && !isNew[win.group]) {
				continue
			}
			fmt.Fprintf(os.Stderr, "warning: %s is pinned by %s (%s) and %s (%s); %s wins (last file in conf.d)\n",
				t, p.group, p.version, win.group, win.version, win.group)
		}
	}
}

func cmdDisable(args []string) int {
	if len(args) == 0 {
		usage()
		return 1
	}
	for _, g := range args {
		file, ok := groupFile(g)
		if !ok {
			return 1
		}
		_ = os.Remove(filepath.Join(confD, g+".toml"))
		fmt.Printf("disabled %s\n", g)
		// Only remove tools that no remaining config still lists.
		for _, tool := range toolsOf(file) {
			out, _ := exec.Command("mise", "ls", "--json", tool).Output()
			if strings.Contains(string(out), `"source"`) {
				fmt.Printf("  keep %s (used by another config)\n", tool)
				continue
			}
			cmd := exec.Command("mise", "uninstall", "--all", tool)
			if err := cmd.Run(); err == nil {
				fmt.Printf("  removed %s\n", tool)
			}
		}
	}
	return 0
}
