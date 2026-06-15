# arch-setup

A gum-based TUI installer for bringing a fresh Arch Linux system up to my baseline.

## Usage

```bash
git clone <this-repo> arch-setup
cd arch-setup
./setup.sh
```

`setup.sh` will:

1. **Bootstrap** the two tools it needs — `gum` (the TUI) and `go-yq` (the
   mikefarah YAML parser) — via `pacman` if they're missing.
2. **Let you pick steps** to run from a checklist (everything pre-selected;
   space toggles, enter confirms).
3. For package steps, **let you pick groups**, then show each group's packages
   with descriptions and a **pre-selected checklist** so you toggle off anything
   you don't want before it installs.

Steps run in the order they appear in `archlinux.packages.yml`.

## Editing what gets installed

Everything lives in [`archlinux.packages.yml`](archlinux.packages.yml). The
schema is documented in the header comment of that file. In short:

- `managers` — the package managers (`repo` → pacman, `aur` → yay) and their
  install commands.
- `steps` — an ordered list the user chooses from. A step either has `run`
  (a list of shell snippets) **or** `install: <manager>` (launches the package
  picker for that manager).
- `packages.<manager>.<group>` — package groups, each with an optional
  `description`, `condition` (a bash expression that must succeed for the group
  to appear), `requires` (other `<mgr>-<group>` entries auto-selected), `post`
  (commands run after the group installs), and a `packages` list. Each package
  has a `name`, optional `desc`, and optional `post` hooks.

### Notes

- Same-manager `requires` are pulled in automatically. Cross-manager
  requirements (e.g. an AUR group needing a repo group) are flagged with a
  reminder — make sure you also run that manager's step.
- Conditions are evaluated up front; groups whose condition fails are skipped.
- A different definition file can be used with
  `ARCH_SETUP_YAML=/path/to/file.yml ./setup.sh`.
