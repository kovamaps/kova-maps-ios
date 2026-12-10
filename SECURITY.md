# Security

Please don't open a public issue for a security problem.

This repository is private, so GitHub's private vulnerability reporting isn't available here. Report a security problem privately to the repository owner on GitHub instead. If the repository becomes public, private vulnerability reporting will be turned on and this file will point to it.

`Secrets.xcconfig` holds the app's keys and is never committed; copy
`Secrets.xcconfig.example` to start one. The app ships no Google or MTA key: those stay on Kova's server, and `Scripts/check-release-secrets.sh` refuses a release build that carries one.
