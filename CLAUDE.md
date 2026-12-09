# CLAUDE.md

* Public open source project: never add PII such as IP addresses, domain names, user names, addresses
  or local paths
* Put feature-branch worktrees in `.worktrees/<name>`

## After changing code
* Say which components need restarting for local dev (`just run <target>`)
* Bump versions per semver: `just bump rust` (server, agent) or `just bump app` (control deck, mobile)
