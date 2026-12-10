# Contributing

Kova Maps is a personal project, but every change is tracked here on GitHub. The workflow every contributor and agent follows is in [AGENTS.md](AGENTS.md).

## Workflow
1. **Problems go in issues.** Bugs and ideas each get an issue, using the templates.
2. **Every change goes in a pull request.** Branch from `experiment/mapbox-2` (the Mapbox app, the product). A fix that also applies to the Apple-style MapKit app on `main` gets a paired PR there.
3. **Merge when it's tested.** CI passes, targeted tests pass, and it's been tried on a device or simulator.
4. **Every change gets a line in [CHANGELOG.md](CHANGELOG.md).**
5. Delete the branch after merge.

## Branch names
`feat/…`, `fix/…`, `chore/…`, `sec/…`, `android/…`, `integration/build-NN`.

## Building
```bash
brew install xcodegen
cp Secrets.xcconfig.example Secrets.xcconfig   # fill in keys
xcodegen
open Waypoint.xcodeproj
```

## Tests
- Swift: `WaypointTests` in Xcode, or `xcodebuild test -scheme Waypoint -only-testing:WaypointTests/<Class>`.
- Data scripts: `python3 -m pytest Scripts supabase/imports`.
- Edge functions: `deno test supabase/functions`.
