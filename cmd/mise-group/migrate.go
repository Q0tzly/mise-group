package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

type miseConfigFile struct {
	Path  string   `json:"path"`
	Tools []string `json:"tools"`
}

func miseConfigFiles() ([]miseConfigFile, error) {
	out, err := exec.Command("mise", "config", "ls", "--json").Output()
	if err != nil {
		return nil, err
	}
	var files []miseConfigFile
	if err := json.Unmarshal(out, &files); err != nil {
		return nil, err
	}
	return files, nil
}

func absClean(path string) string {
	abs, err := filepath.Abs(path)
	if err != nil {
		return filepath.Clean(path)
	}
	return filepath.Clean(abs)
}

func samePath(a, b string) bool {
	if absClean(a) == absClean(b) {
		return true
	}
	resolvedA, errA := filepath.EvalSymlinks(a)
	resolvedB, errB := filepath.EvalSymlinks(b)
	return errA == nil && errB == nil && absClean(resolvedA) == absClean(resolvedB)
}

func canonicalPath(path string) string {
	abs := absClean(path)
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		return absClean(resolved)
	}
	return abs
}

func canonicalConfigLocation(path string) string {
	abs := absClean(path)
	dir, base := filepath.Split(abs)
	if dir != string(os.PathSeparator) {
		dir = strings.TrimSuffix(dir, string(os.PathSeparator))
	}
	if resolved, err := filepath.EvalSymlinks(dir); err == nil {
		dir = absClean(resolved)
	}
	return filepath.Join(dir, base)
}

func pathWithin(root, path string) bool {
	rel, err := filepath.Rel(canonicalPath(root), canonicalConfigLocation(path))
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator))
}

func isGroupManagedConfig(path string) bool {
	for _, group := range allGroups() {
		if samePath(path, filepath.Join(confD, group+".toml")) ||
			samePath(path, filepath.Join(groupsDir, group+".toml")) {
			return true
		}
	}
	return false
}

func isUserMiseConfig(path, home string) bool {
	if pathWithin(confD, path) {
		return true
	}
	configHome := os.Getenv("XDG_CONFIG_HOME")
	if configHome == "" {
		configHome = filepath.Join(home, ".config")
	}
	if pathWithin(filepath.Join(configHome, "mise"), path) {
		return true
	}
	for _, name := range []string{"mise.toml", "mise.local.toml", ".mise.toml", ".mise.local.toml"} {
		if samePath(path, filepath.Join(home, name)) {
			return true
		}
	}
	return samePath(path, filepath.Join(home, ".mise", "config.toml"))
}

type managedTool struct {
	group string
	entry toolEntry
}

type invalidGroupLink struct {
	group string
	link  string
}

func canonicalGroupLink(group string) (present, valid bool) {
	link := filepath.Join(confD, group+".toml")
	if _, err := os.Lstat(link); err != nil {
		return false, false
	}
	return true, samePath(link, filepath.Join(groupsDir, group+".toml"))
}

func collectEnabledManagedTools() (map[string]managedTool, []invalidGroupLink, error) {
	managed := make(map[string]managedTool)
	var invalid []invalidGroupLink
	for _, group := range allGroups() {
		present, valid := canonicalGroupLink(group)
		if !present {
			continue
		}
		link := filepath.Join(confD, group+".toml")
		if !valid {
			invalid = append(invalid, invalidGroupLink{group: group, link: link})
			continue
		}
		path := filepath.Join(groupsDir, group+".toml")
		entries, err := toolEntriesOfStrict(path)
		if err != nil {
			return nil, invalid, fmt.Errorf("%s: %w", path, err)
		}
		for _, entry := range entries {
			managed[entry.tool] = managedTool{group: group, entry: entry}
		}
	}
	return managed, invalid, nil
}

func warnInvalidGroupLinks(invalid []invalidGroupLink) {
	for _, link := range invalid {
		fmt.Fprintf(os.Stderr, "warning: ignoring %s because %s does not resolve to its group file\n", link.group, link.link)
	}
}

type migrationEdit struct {
	path     string
	tool     string
	group    string
	source   toolEntry
	target   toolEntry
	specDiff bool
}

type migrationSkip struct {
	path   string
	tool   string
	reason string
}

func migrationSpecDiff(source, target toolEntry) bool {
	// Versions can match while install-affecting inline table keys differ,
	// so migration warns unless the complete value is textually identical.
	return strings.TrimSpace(source.value) != strings.TrimSpace(target.value)
}

func migrationPlanDetailed(filter map[string]bool) ([]migrationEdit, []migrationSkip, []invalidGroupLink, error) {
	managed, invalid, err := collectEnabledManagedTools()
	if err != nil {
		return nil, nil, invalid, err
	}
	configs, err := miseConfigFiles()
	if err != nil {
		return nil, nil, invalid, fmt.Errorf("mise config ls --json: %w", err)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return nil, nil, invalid, err
	}

	var edits []migrationEdit
	var skips []migrationSkip
	for _, config := range configs {
		if isGroupManagedConfig(config.Path) {
			continue
		}
		var wanted []string
		for _, tool := range config.Tools {
			if len(filter) > 0 && !filter[tool] {
				continue
			}
			if _, ok := managed[tool]; ok {
				wanted = append(wanted, tool)
			}
		}
		if len(wanted) == 0 {
			continue
		}
		if !isUserMiseConfig(config.Path, home) {
			for _, tool := range wanted {
				skips = append(skips, migrationSkip{path: config.Path, tool: tool, reason: "outside user config"})
			}
			continue
		}

		entries, err := toolEntriesOfStrict(config.Path)
		if err != nil {
			return nil, nil, invalid, fmt.Errorf("%s: %w", config.Path, err)
		}
		byTool := make(map[string]toolEntry, len(entries))
		for _, entry := range entries {
			byTool[entry.tool] = entry
		}
		for _, tool := range wanted {
			source, ok := byTool[tool]
			if !ok {
				skips = append(skips, migrationSkip{path: config.Path, tool: tool, reason: "not a simple one-line entry"})
				continue
			}
			target := managed[tool]
			edits = append(edits, migrationEdit{
				path:     config.Path,
				tool:     tool,
				group:    target.group,
				source:   source,
				target:   target.entry,
				specDiff: migrationSpecDiff(source, target.entry),
			})
		}
	}

	sort.Slice(edits, func(i, j int) bool {
		if edits[i].path == edits[j].path {
			return edits[i].tool < edits[j].tool
		}
		return edits[i].path < edits[j].path
	})
	sort.Slice(skips, func(i, j int) bool {
		if skips[i].path == skips[j].path {
			return skips[i].tool < skips[j].tool
		}
		return skips[i].path < skips[j].path
	})
	return edits, skips, invalid, nil
}

func migrationPlan(filter map[string]bool) ([]migrationEdit, []migrationSkip, error) {
	edits, skips, invalid, err := migrationPlanDetailed(filter)
	warnInvalidGroupLinks(invalid)
	return edits, skips, err
}

func resolveExistingPath(path string) string {
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved
	}
	return path
}

func backupConfigFile(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	st, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	base := fmt.Sprintf("%s.bak.%s", path, time.Now().Format("20060102150405"))
	backup := base
	for i := 1; ; i++ {
		if _, err := os.Lstat(backup); os.IsNotExist(err) {
			break
		}
		backup = fmt.Sprintf("%s.%d", base, i)
	}
	return backup, os.WriteFile(backup, data, st.Mode().Perm())
}

func entryValueForWarning(entry toolEntry) string {
	if strings.TrimSpace(entry.value) == "" {
		return "(no version)"
	}
	return strings.TrimSpace(entry.value)
}

func migrationPathCount(edits []migrationEdit) int {
	paths := make(map[string]bool)
	for _, edit := range edits {
		paths[edit.path] = true
	}
	return len(paths)
}

func cmdMigrate(args []string) int {
	apply := false
	if len(args) > 0 {
		switch args[0] {
		case "--apply":
			apply = true
			args = args[1:]
		case "--dry-run":
			args = args[1:]
		}
	}
	if len(args) > 0 && strings.HasPrefix(args[0], "-") {
		fmt.Fprintln(os.Stderr, "usage: mise-group migrate [--dry-run|--apply] [tool]...")
		return 1
	}

	filter := make(map[string]bool)
	for _, tool := range args {
		filter[tool] = true
	}
	edits, skips, err := migrationPlan(filter)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	for _, skip := range skips {
		fmt.Printf("skipped %s in %s (%s)\n", skip.tool, skip.path, skip.reason)
	}
	for _, edit := range edits {
		if edit.specDiff {
			fmt.Fprintf(os.Stderr, "warning: %s is %s in %s but %s in group %s\n",
				edit.tool, entryValueForWarning(edit.source), edit.path, entryValueForWarning(edit.target), edit.group)
		}
	}
	if len(edits) == 0 {
		fmt.Println("nothing to migrate")
		return 0
	}

	if !apply {
		for _, edit := range edits {
			fmt.Printf("would remove %s from %s (managed by %s)\n", edit.tool, edit.path, edit.group)
		}
		fmt.Printf("%d entries would be removed from %d config files (dry run; use --apply)\n",
			len(edits), migrationPathCount(edits))
		return 0
	}

	editsByPath := make(map[string][]migrationEdit)
	var paths []string
	for _, edit := range edits {
		if _, ok := editsByPath[edit.path]; !ok {
			paths = append(paths, edit.path)
		}
		editsByPath[edit.path] = append(editsByPath[edit.path], edit)
	}

	removed := 0
	modifiedFiles := 0
	for _, path := range paths {
		writePath := resolveExistingPath(path)
		lines, err := readLines(writePath)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		updated := lines
		for _, edit := range editsByPath[path] {
			updated = removeToolFromLines(updated, edit.tool)
		}
		if equalLines(lines, updated) {
			for _, edit := range editsByPath[path] {
				fmt.Printf("skipped %s in %s (entry disappeared before write)\n", edit.tool, path)
			}
			continue
		}
		backup, err := backupConfigFile(writePath)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if err := writeLines(writePath, updated); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		fmt.Printf("backed up %s to %s\n", path, backup)
		for _, edit := range editsByPath[path] {
			fmt.Printf("removed %s from %s\n", edit.tool, path)
			removed++
		}
		modifiedFiles++
	}
	fmt.Printf("%d entries removed from %d config files\n", removed, modifiedFiles)
	return 0
}
