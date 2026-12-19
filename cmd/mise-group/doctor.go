package main

import (
	"fmt"
	"path/filepath"
	"sort"
)

func countPhrase(n int, singular, plural string) string {
	if n == 1 {
		return fmt.Sprintf("1 %s", singular)
	}
	return fmt.Sprintf("%d %s", n, plural)
}

func doctorGroupLinks() (map[string]bool, []string) {
	valid := make(map[string]bool)
	var issues []string
	for _, group := range allGroups() {
		present, canonical := canonicalGroupLink(group)
		if !present {
			continue
		}
		if !canonical {
			link := filepath.Join(confD, group+".toml")
			issues = append(issues, fmt.Sprintf("[link] %s: %s does not resolve to its group file", group, link))
			continue
		}
		valid[group] = true
	}
	return valid, issues
}

func doctorConflicts(enabled map[string]bool) []string {
	groups := make([]string, 0, len(enabled))
	for group := range enabled {
		groups = append(groups, group)
	}
	sort.Slice(groups, func(i, j int) bool {
		return groups[i]+".toml" < groups[j]+".toml"
	})

	var issues []string
	pins := make(map[string][]groupPin)
	for _, group := range groups {
		path := filepath.Join(groupsDir, group+".toml")
		entries, err := toolEntriesOfStrict(path)
		if err != nil {
			issues = append(issues, fmt.Sprintf("[group] %s: %v", group, err))
			continue
		}
		for _, entry := range entries {
			if entry.version != "" {
				pins[entry.tool] = append(pins[entry.tool], groupPin{group: group, version: entry.version})
			}
		}
	}

	tools := make([]string, 0, len(pins))
	for tool := range pins {
		tools = append(tools, tool)
	}
	sort.Strings(tools)
	for _, tool := range tools {
		ps := pins[tool]
		if len(ps) < 2 {
			continue
		}
		winner := ps[len(ps)-1]
		for _, pin := range ps[:len(ps)-1] {
			if pin.version == winner.version {
				continue
			}
			issues = append(issues, fmt.Sprintf("[conflict] %s is pinned by %s (%s) and %s (%s); %s wins (last file in conf.d)",
				tool, pin.group, pin.version, winner.group, winner.version, winner.group))
		}
	}
	return issues
}

func doctorOthers() string {
	state, err := buildSyncState()
	if err != nil {
		return fmt.Sprintf("[others] check failed: %v", err)
	}
	upToDate, err := othersUpToDate(state.lines)
	if err != nil {
		return fmt.Sprintf("[others] could not read %s: %v", filepath.Join(groupsDir, othersGroup+".toml"), err)
	}
	if upToDate {
		return ""
	}
	return fmt.Sprintf("[others] stale: %d added, %d removed (run `mise-group sync`)", state.added, state.removed)
}

func doctorMigration() string {
	edits, _, _, err := migrationPlanDetailed(nil)
	if err != nil {
		return fmt.Sprintf("[migrate] check failed: %v", err)
	}
	if len(edits) == 0 {
		return ""
	}
	return fmt.Sprintf("[migrate] %s can be removed from %s (run `mise-group migrate`)",
		countPhrase(len(edits), "duplicate entry", "duplicate entries"),
		countPhrase(migrationPathCount(edits), "config file", "config files"))
}

func cmdDoctor(args []string) int {
	if len(args) != 0 {
		usage()
		return 1
	}

	validEnabled, issues := doctorGroupLinks()
	issues = append(issues, doctorConflicts(validEnabled)...)
	if issue := doctorOthers(); issue != "" {
		issues = append(issues, issue)
	}
	if issue := doctorMigration(); issue != "" {
		issues = append(issues, issue)
	}

	if len(issues) == 0 {
		fmt.Println("no issues found")
		return 0
	}
	for _, issue := range issues {
		fmt.Println(issue)
	}
	fmt.Printf("%s found\n", countPhrase(len(issues), "issue", "issues"))
	return 1
}
