# mise-group

English | [日本語](README.ja.md)

A small CLI to enable and disable [mise](https://mise.jdx.dev) tools by group.

> Unofficial companion CLI for mise. Not affiliated with the mise project.

mise itself has no place for "tools I want to keep on file but not install right now". Write a tool in `mise.toml` or `conf.d/` and `mise install` installs it; delete it and you forget it was ever a candidate. mise-group covers the gap in between:

- Group definitions (TOML files with a `[tools]` section) live in a groups directory as a **catalog**
- A group is enabled solely by the presence of a symlink at `~/.config/mise/conf.d/<name>.toml`
- There is no state file. The links are canonical, so creating or removing them by hand never breaks anything

It started as a script in the author's dotfiles and was extracted into its own repository.

## Setup

The recommended way is to let mise itself install it (mise then handles versioning and upgrades):

```sh
mise use -g "github:Q0tzly/mise-group@latest"
```

Alternatively, `install.sh` installs the release binary into `~/.local/bin` without going through mise:

```sh
git clone https://github.com/Q0tzly/mise-group.git
cd mise-group
./install.sh
```

- It creates the groups directory `~/.config/mise/groups/` if needed
- Implemented in Go (standard library only, static binary). v0.1 was a bash version

## Usage

A group is a TOML file with a `[tools]` section. See `examples/groups/` for an example.

```toml
# ~/.config/mise/groups/media.toml
[tools]
ffmpeg = "latest"
```

```sh
mise-group list                  # list groups ([x] = enabled)
mise-group enable media          # enable and run mise install
mise-group enable --no-install media  # just create the link
mise-group disable media         # disable and remove tools unique to that group
mise-group sync                  # regenerate the catch-all "others" group
mise-group sync --check          # exit non-zero if others is stale, without writing
mise-group create media          # create an empty group
mise-group assign --to media ffmpeg  # move ffmpeg into the media group
mise-group migrate               # dry-run cleanup of duplicates in hand-written config
mise-group migrate --apply       # remove those duplicates, with backups
mise-group doctor                # check links, conflicts, stale others, and duplicates
mise-group names                 # group names only (for scripts)
```

- `sync` scans `mise ls --json` and writes tools that are not in any non-`others` group to `others.toml`. Both configured tools and installed-only tools are included; configured tools keep their requested version, while installed-only tools use `latest`. `others.toml` is generated, so move tools out of it with `assign` instead of editing it by hand. `sync` never edits your existing `config.toml` or `conf.d` files. `sync` and `assign` only edit the catalog; use `enable` separately to activate a group. `sync --check` performs the same comparison without writing and exits non-zero when `others.toml` would change, which makes it suitable for dotfiles CI
- `assign --to <group> <tool>...` moves tools between groups and preserves their version specifications. A tool that is not in any group yet can be assigned directly if `mise ls` knows it. Group names may use ASCII letters, digits, `.`, `_`, and `-`; they must start with a letter or digit, and dots cannot repeat or appear at the end
- `migrate` is a dry run unless `--apply` is given. It removes a tool from hand-written user config only when an enabled group already manages that tool; for safety, "enabled" here means the `conf.d` link resolves to that group file. Group files themselves, mise-group links, and system config are never edited. Before writing, it creates a `<path>.bak.<timestamp>` backup. If the original value differs from the group value — including inline-table options such as `os` or `allow_builds` — it prints a warning because those options will be lost
- `doctor` is read-only diagnostics. It reports `conf.d` links that do not resolve to their group files, version conflicts among enabled groups, a stale `others.toml`, and duplicate entries that `migrate` can remove. It exits non-zero when it finds any issue
- `disable` never removes tools that also appear in other still-enabled configs
- If two enabled groups pin **different versions of the same tool**, mise resolves the conflict itself: the version from the file whose name sorts last in `conf.d/` wins (`zzz.toml` beats `aaa.toml`), regardless of which version is newer, and mise gives no warning. `mise-group enable` prints a warning when the group it enables creates such a conflict, but still enables it. Disabling the winning group then makes the other group's pin the requested version — nothing is uninstalled while another config still lists the tool, but if that version was never installed it shows as missing until the next `mise install`. Verified with mise 2026.11.5
- The directories can be changed with environment variables:
  - `MISE_GROUPS_DIR`: where group definitions live. Default is `~/.config/mise/groups`. If a `<repo>/mise/groups` directory exists two levels above the executable (the legacy layout from when it shipped inside dotfiles), that takes precedence
  - `MISE_CONF_D`: where the links go. Default is `~/.config/mise/conf.d`

## Using it with dotfiles

Group definitions can live in your dotfiles while the tool itself comes from this repository.

The author's dotfiles are a working reference:

- [Q0tzly/dotfiles](https://github.com/Q0tzly/dotfiles) — the group definitions live in [`config/mise/groups/`](https://github.com/Q0tzly/dotfiles/tree/main/config/mise/groups) (11 groups)
- Those definitions are linked to `~/.config/mise/groups`
- The dotfiles' base tools include `"github:Q0tzly/mise-group"`, so mise distributes the binary itself (on first-time setup only, install.sh borrows it ahead of time via `mise exec`)

## Tests

```sh
tests/run.sh   # builds the binary and verifies behavior against a stub mise; never touches a real one
go vet ./...
```

Releases: pushing a tag (`v*`) makes GitHub Actions cross-build four targets
(darwin/linux × arm64/amd64) from a single runner and upload them to
GitHub Releases.

## License

Apache License 2.0 (see `LICENSE`)
