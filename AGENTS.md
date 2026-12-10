# Working on Kova Maps

These rules apply to every person and every agent thread working in this repo.

## The order: issue → PR → merge → close
1. **Found a bug or something to scope out? Open an issue first.** Use the Bug report or Feature form. Search open issues before filing a duplicate.
2. **Fix it on a branch and open a PR.** Put `Fixes #<issue>` in the PR body so GitHub links the two and closes the issue on merge.
3. **Merge only when it's tested.** The Checks workflow passes, targeted tests pass, it's been tried on a device or simulator, and the review bar is met.
4. **After the merge:** the issue closes by itself through `Fixes #…`. Close it by hand if the PR didn't use that line. Delete the branch and its local worktree.

A device or TestFlight build is never a substitute. If it shipped, there is a PR for it.

## Branches
- `experiment/mapbox-2`: the product (Mapbox). PRs go here by default.
- `main`: the Apple-style MapKit app. A fix that applies to both gets a paired PR.
- Names: `feat/…`, `fix/…`, `chore/…`, `sec/…`, `android/…`, `integration/build-NN`.
- Always push branches. Don't leave work only on the Mac.

## Every PR
- A line in `CHANGELOG.md` under `[Unreleased]`.
- The PR template filled in: what, why, how it was tested.
- Only essential files: no scratch scripts, local logs or `Secrets.xcconfig`.

See [CONTRIBUTING.md](CONTRIBUTING.md) for build and test commands.
