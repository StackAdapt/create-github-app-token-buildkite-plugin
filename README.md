# Create GitHub App Token

A Buildkite plugin to generate GitHub App installation tokens for use in your pipelines. The created token expires after 1 hour (https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app)

## Usage in Buildkite Pipeline

```yaml
steps:
  - label: 'Run with GitHub token'
    plugins:
      - ./.buildkite/create-github-app-token:
          app-id: ${GITHUB_APP_ID}
          private-key: ${GITHUB_PRIVATE_KEY}
          env-var-name: GITHUB_TOKEN
    command: |
      # $GITHUB_TOKEN is now set; never echo it into the log.
      gh pr view "$BUILDKITE_PULL_REQUEST" --json title
```

## Plugin Parameters

- `app-id`: (Optional) The GitHub App ID (if not provided, will be retrieved from the environment variable)
- `private-key`: (Optional) The private key content for the GitHub App (if not provided, will be retrieved from the environment variable)
- `env-var-name`: (Optional) Name of the environment variable to set. Defaults to `GITHUB_TOKEN`.
- `api-url`: (Optional) The GitHub API base URL, for GitHub Enterprise Server. Defaults to `https://api.github.com`.

## How It Works

1. The hook signs a JWT for the app (RS256, valid for 10 minutes) with its private key.
2. It lists the app's installations and creates an installation token for the first one. The token expires after 1 hour.
3. It sets the token in the job's environment with `buildkite-agent env set`, under `env-var-name` (`GITHUB_TOKEN` by default).

The JWT and the token go to `curl` and `buildkite-agent` on stdin, never as command-line arguments, which other processes on the host could read. Each GitHub request times out after 20s and is retried up to 3 times.

The app ID and private key come from, in order: the plugin's settings, the `APP_ID` and `PRIVATE_KEY` variables (or `BUILDKITE_GITHUB_ID_SECRET` and `BUILDKITE_GITHUB_PRIVATE_KEY_SECRET`), then Buildkite secrets named `APP_ID` and `PRIVATE_KEY`.

## Requirements

- `bash` and `curl` (7.55 or later).
- One of `openssl`, `node` or `ruby`, to sign the JWT.
- `jq`, recommended. Without it the hook reads GitHub's responses with `grep`, which relies on the order GitHub lists fields in.

There is nothing to compile. An earlier Go version built itself in every job, which took about 10s.

## Development

The hook is `hooks/pre-command`. Run the tests, which stand in for GitHub and `buildkite-agent`, with:

```bash
tests/pre-command.test.sh
```
