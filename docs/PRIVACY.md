# Privacy

LimitChecker is designed to read subscription-limit information locally.

## Data it reads

The native helper opens the Claude Code and Codex CLIs already installed on the
current Mac. It issues Claude Code's built-in `/usage` command and asks Codex
through its local `codex app-server` interface (`account/rateLimits/read`).
Those CLIs authenticate using their own existing local sessions.

Codex's answer also contains an account identifier and plan details. The helper
passes on only the percentages and reset times and discards the rest.

LimitChecker does not collect passwords, API keys, OAuth tokens, prompts, source
code, repository paths, chat content, or account identifiers.

## Data it stores

The app stores a rolling twelve-hour history containing only a timestamp and
two percentage values. The file is located at:

`~/Library/Application Support/LimitChecker/history.json`

Delete that file, or the entire `LimitChecker` directory in Application
Support, to remove the history.

## Network use

LimitChecker has no first-party server and does not send data to a service run
by this project. The installed Claude Code and Codex CLIs may contact their own
providers as part of their normal startup and authentication behavior. Their
privacy policies apply to that traffic.

### Update check

Once a day, and whenever you ask for it explicitly, the app requests the public
GitHub release feed of this repository to learn whether a newer version exists:

`https://api.github.com/repos/alexanderhayward-dev/limitchecker/releases/latest`

The request is unauthenticated and carries no identifier: only the standard
`User-Agent` naming the app and its version. GitHub sees the originating IP
address, as with any web request. No usage data, limit values, or account
information leave the Mac. The session is ephemeral, so no cookies or caches
persist between checks.

Turn the check off under the `...` menu in the app: **Automatisch nach Updates
suchen**. With it off, the app makes no network requests at all unless you press
**Jetzt nach Updates suchen**.

### Installing an update

When an update is installed — automatically, or by pressing the button if
**Updates automatisch installieren** is off — the app downloads two files from
the same release: the ZIP archive and its `.sha256` digest. Both are public
GitHub download URLs and the requests carry no identifier beyond the
`User-Agent`. Nothing is uploaded. The download is verified against the digest
before it replaces the installed app.
