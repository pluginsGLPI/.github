# pluginsGLPI/.github

Default community health files (issue and pull request templates, security policy) for every repository of the organization that does not define its own.

## Organization files sync

Files in `sync/files/` are pushed through a pull request to every non archived repository of the organization tagged with the `sync-org-files` topic; paths listed in `sync/delete.txt` are removed from them.
Files in `sync/files-public/` are pushed the same way to public repositories only, and removed from private ones.
Files in `sync/files-transifex/` are pushed the same way to repositories synchronized with Transifex (with a `.tx/config` file) and never removed; the synced `locales-sync.yml` workflow opens the translation pull requests with the `GLPI_PROJECT_BOT` GitHub App.
After each successful run of the automatic tag workflow, the synced `open-xml-update-pr.yml` workflow opens a pull request copying the `<version>` block of the matching tag's plugin XML (`plugin.xml` or `<plugin_key>.xml`) to the default branch, with the `GLPI_PROJECT_BOT` GitHub App, which needs the pull requests write permission; the pull request is assigned to the author of the merged pull request that bumped the version.
Issues labelled `need feedback` are closed by the stale workflow after 44 days without activity; the synced `need-feedback.yml` workflow removes the label when the issue author comments.
Pull requests modifying translation files (`locales/*.po` or `locales/*.mo`) are closed by the synced `locales-guard.yml` workflow when the repository has a `.tx/config` file, since Transifex overwrites them; the `i18n-updates*` branches of the translation sync are allowed.
Repository settings in `sync/settings.json` (any field of the [update a repository](https://docs.github.com/rest/repos/repos#update-a-repository) API) are applied directly to the same repositories, along with release immutability, Dependabot alerts and security updates, and private vulnerability reporting, secret scanning and push protection (public repositories only).
The protection of the default branch and of `X.Y/bugfixes` branches is aligned on `sync/branch-protection.json` (body of the [update branch protection](https://docs.github.com/rest/branches/branch-protection#update-branch-protection) API).
Labels in `sync/labels.json` (`name`, `color` and `description`) are created, or updated when their color or description differs; other labels of the repositories are kept.
This repository gets the same settings, security features and branch protection, but no label, synced file nor deletion: its own `dependabot.yml` is maintained by hand.

### Subscribe a repository

```bash
gh repo edit pluginsGLPI/<repository> --add-topic sync-org-files
```

The repository must also be granted to the sync GitHub App installation, otherwise it is skipped; it is picked up on the next run (push on `main` touching `sync/`, weekly schedule, or manual dispatch of the `Sync organization files` workflow).

### Rules

- Edit synced files here, never in the target repositories: local changes are overwritten on the next run.
- `{PLUGIN}` in a synced file is replaced by the target repository name.
- `{GLPI_VERSION}` is replaced by the `glpi-version` currently set in the target continuous integration workflow (`12.0.x` when missing or not in the `X.Y.x` or `X.Y.Z` format).
- Lines following `db-image` in the target continuous integration workflow (plugin specific inputs and secrets of the `ci` job) are kept.
- Action references (`uses: "owner/action@ref" # version`) already set in a target file are kept when their version is not lower than the one set here, so the target Dependabot updates them without conflicting with the sync pull request; otherwise, or when either version is unknown, the reference set here applies, and this repository's Dependabot keeps it up to date.
- The npm entry of `dependabot.yml` is dropped when the target has no `package.json`.
- Every `dependabot.yml` entry is duplicated with a `target-branch` for each branch of `sync/maintained-branches.txt` existing in the target: add a new `X.Y/bugfixes` branch there when it opens, remove it at its end of life.
- Pull requests merged into a branch are forward-ported to the next one, the protected `X.Y/bugfixes` branches sorted by version then the default branch: the chain follows new branches without any change here. Pull requests labelled `no forward-port` or opened by bots (except forward-port pull requests) are skipped.
- To add a label, append it to `sync/labels.json`; renaming one there creates a new label and leaves the old one in place.
- The manual dispatch runs in dry run mode by default and only prints the changes.
