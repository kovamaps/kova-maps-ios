# Contributing

Kova Maps is a personal project, but every change is tracked here on GitHub. The workflow every contributor and agent follows is in [AGENTS.md](AGENTS.md).

## Workflow
The workflow (issues, pull requests, changelog lines, branch names) is in [AGENTS.md](AGENTS.md); this file only covers building and testing.

## Building
```bash
brew install xcodegen
cp Secrets.xcconfig.example Secrets.xcconfig   # fill in keys
xcodegen
open Waypoint.xcodeproj
```

## Tests
- Swift: `WaypointTests` in Xcode, or `xcodebuild test -project Waypoint.xcodeproj -scheme Waypoint -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:WaypointTests/<Class>`.
- Data scripts: `python3 -m pytest Scripts supabase/imports`. They need `pip install pytest osmium numpy duckdb rasterio boto3` and PostgreSQL's binaries on `PATH` for the SQL tests (CI's `checks.yml` sets up the same).
- Edge functions: `deno check supabase/functions/*/index.ts` and `deno test supabase/functions`.
