# source-mirror

Publishes a filtered copy of a repository into a folder of another git repository (the
*mirror*), as one commit per release. It is meant for handing application code to a
client without the CI/CD, deployment, AI tooling and internal documentation that live
next to it.

Several repositories can publish into the same mirror: each one owns the folder named
after it (`$REPO_NAME`) and never touches the others.

## Use it in a release pipeline

Add the step at the end of `.lighthouse/jenkins-x/release.yaml`, after the promotion:

```yaml
- image: uses:jaraxasoftware/jaraxa-pipeline-catalog/tasks/source-mirror/sync.yaml@versionStream
  name: ''
  resources: {}
```

It publishes the commit that triggered the pipeline (`PULL_BASE_SHA`), not the working
tree, so build output and the release commit of the pipeline never reach the mirror. The
commit message in the mirror is `Release <repository> v<version>`; no source commit
message, author or hash is copied.

## The `.source-mirror` manifest

The repository says what is published in a `.source-mirror` file at its root:

```text
# Top-level entries that are published
include src
include package.json

# Top-level entries that stay private
exclude charts
exclude README.md

# Files left out of the included entries (git glob pathspec)
exclude-pattern **/*.md
exclude-pattern src/internal
```

- `include` and `exclude` take one top-level entry (file or folder) each.
- A comment takes its own line, starting with `#`; the rest of a directive line is the path.
- Every top-level entry of the repository must have an `include` or an `exclude` line.
  The step fails on an unlisted entry, so a new folder is never published, or left out,
  by accident.
- `exclude-pattern` is a git pathspec with `glob` magic, relative to the repository
  root: `**/*.md` matches at any depth, `pet/docs` matches that folder and its content.
- The manifest itself is never published.
- A tracked file is published even when a `.gitignore` matches it.

## The `source-mirror-git` secret

The step reads the destination from a secret in the namespace where the pipelines run:

| Key | Content |
|---|---|
| `url` | HTTPS URL of the mirror repository |
| `username` | user for basic auth; any value when `password` is an access token |
| `password` | password or access token with write access to the mirror |
| `branch` | optional, branch to publish to (default `main`) |

The branch must already exist. Without the secret the step fails and says so; the rest
of the pipeline is not affected because the step runs last.

## Behaviour

- Nothing new to publish: the step ends without a commit.
- Another repository pushed first: the step starts again on the new tip, up to 5 times.
- `SOURCE_MIRROR_DRY_RUN=true` (for instance in the `stepTemplate` of a pull request
  pipeline) does everything except the push and prints the files that would change. On
  a pull request the head of the pull request is evaluated, which makes the step a check
  of the manifest.
- `SOURCE_MIRROR_REF` overrides the commit to publish.

## Tests

```bash
tasks/source-mirror/test/run.sh                                        # local sh
SYNC_IMAGE=ghcr.io/jenkins-x/jx-boot:3.11.107 tasks/source-mirror/test/run.sh   # step image
```

The tests extract the script from `sync.yaml` and run it against throwaway repositories
served over HTTP with basic auth. They need `git`, `python3` and `yq` (v4).
