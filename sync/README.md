# Git-driven CVMFS releases

Git controls which releases are on `sw.escape.eu`. You change a pin file in a pull request. GitHub Actions builds the tarball. A job on the CVMFS publisher node publishes it.

## How it works

```
release.env change ──merge──> build workflow ──> _release.yaml ──> GitHub Release + attestation
                                                                          │
                                       publisher node, every 15 minutes   │
                                                                          ▼
                       cvmfs-sync.sh: verify, then publish /cvmfs/sw.escape.eu/<package>/<label>
```

- One script, `sync/cvmfs-sync.sh`, serves all packages. The file `sync/packages.conf` lists them.
- One workflow, `.github/workflows/_release.yaml`, creates every release. The node trusts this one file as the only signer.
- The publisher node only connects out to GitHub. Nothing connects in to it.
- The EESSI project uses the same idea. The build and the publication are separate. A poller on the publisher ingests only what git approves.

## The packages

| Package | Pin key in `release.env` | CVMFS directory |
|---|---|---|
| `celebi` | `SOURCE_REF` (Celebi commit) | `celebi/` |
| `yuki` | `SOURCE_REF` (Yuki commit), `CELEBI_REF`, `RABBITMQ_VERSION` | `yuki/` |
| `rucio` | `VERSION` | `rucio/` |
| `rucio-rbac` | `SOURCE_REF` (commit of `hdemule/rucio`) | `rucio/` |
| `reana` | `VERSION` | `reana/` |
| `atlasopenmagic` | `VERSION` | `atlasopenmagic/` |
| `rucio-jupyterlab` | `VERSION` | `rucio-jupyterlab/` |
| `pi` | `VERSION` | `pi/` |
| `root-mcp` | `VERSION` | `mcp/root-mcp/` |
| `atlasopenmagic-mcp` | `VERSION` | `mcp/atlasopenmagic-mcp/` |

- The pin files are in the repository directory of each package. For the `mcp` packages, they are in `mcp/<name>/`.
- With `VERSION`, the label on CVMFS is the version. With `SOURCE_REF`, the label ends with the first 12 characters of the commit.
- For `pi` and `rucio-jupyterlab`, the build takes the version from its own files (`pi/app/package.json`, `RUCIO_EXT_VERSION` in the script). Keep `release.env` equal to it. The release workflow stops the build if they differ.
- The `mcp` packages have no `release.env` yet. The script skips them until you add one.

## The two gates

Each package has two pin files. Each file has its own pull request, so each step has its own review.

| File | Key | Merging the change |
|---|---|---|
| `<package>/release.env` | `VERSION` or `SOURCE_REF` | Builds the release. The node publishes it under its own label. `latest` does not move. |
| `<package>/latest.env` | `LATEST` | Moves the `latest` symlink to a release that is already published. |

- An empty `LATEST`, or no `latest.env` file, means that git does not manage `latest`.
- `rucio` and `rucio-rbac` share one CVMFS directory and have no `latest`.
- Before you set `LATEST`, check what `latest` points to now: `readlink /cvmfs/sw.escape.eu/<dir>/latest`.

## Release a new version

1. Change the pin in `<package>/release.env`. For Yuki, check `CELEBI_REF` too.
2. Open a pull request. A pull request builds the tarball to test it. It creates no release.
3. Merge the pull request. The merge builds the tarball again and creates the release `<package>-<12 characters, or version>`.
4. Watch the workflow in the Actions tab.
5. Wait for the timer (at most 15 minutes) or run the sync by hand:

   ```bash
   ./sync/cvmfs-sync.sh celebi
   ```

6. Check the release on the publisher node:

   ```bash
   ls /cvmfs/sw.escape.eu/<dir>/
   cvmfs_server list-catalogs sw.escape.eu
   ```

7. To make it the default, set `LATEST` in `<package>/latest.env`. Open a second pull request and merge it.

You can also start a build by hand from the Actions tab (`Run workflow`). The build creates a release, but the node publishes only the release that a pin names.

## What the sync script checks

For each pinned release that is not on CVMFS, `cvmfs-sync.sh` does these steps. It stops at the first failure and starts no transaction.

1. It downloads the GitHub Release.
2. It checks that the release holds one tarball and a `.sha256` file that names it.
3. It checks the checksum.
4. It checks the build attestation with `gh attestation verify`. The tarball must come from `_release.yaml`, on `main`, on a GitHub-hosted runner.
5. It checks the label. With `VERSION`, the label must equal the pin. With `SOURCE_REF`, it must end with the first 12 characters of the commit.
6. It starts a CVMFS transaction, extracts the tarball and publishes. If a step fails, it aborts the transaction.

The script never runs code from a pin file or from `packages.conf`. It reads only lines that match a strict pattern.

If a package fails, the script goes on with the next package and exits with code 1. If the release does not exist yet, the script logs a warning and exits with code 0. The build is still running, or it failed. GitHub sends a message for a failed build.

## Add a package

1. Add one line to `sync/packages.conf`: the name, the repository directory, the CVMFS directory, the tarball prefix and the pin key.
2. Make the build workflow follow the pattern of an existing one (for example `build_reana_tarball.yaml`):
   - A `pull_request` trigger that builds the tarball, and a `push` trigger on `<dir>/release.env`.
   - A step that reads the pin. The build job gives the pin to the release job as an output.
   - A `release` job that calls `_release.yaml`, but not for pull requests.
3. Add `<dir>/release.env` with the pin. Add `latest.env` if git must manage `latest`.
4. Add a test case to `sync/test-cvmfs-sync.sh` if the package needs a new behaviour.

## Set up the publisher node

Do this once.

1. Log in as the repository owner (`cvswescapeu`). Clone the repository on branch `main`:

   ```bash
   git clone https://github.com/vre-hub/escape-cvmfs.git ~/escape-cvmfs
   ```

2. Make sure that `gh` is on the node and that it supports `gh attestation verify --source-ref`. Run `gh attestation verify --help`.
3. Create a GitHub token with read-only access to public repositories. Put it in `/etc/cvmfs-sync.env`, mode 600, owner root:

   ```
   GH_TOKEN=<token>
   ```

   Add `CVMFS_SYNC_ISSUES=true` and the permission `issues: write` if you want the script to open an issue when a package fails.

4. Verify a real release by hand:

   ```bash
   gh release download celebi-<12 characters> -R vre-hub/escape-cvmfs -p '*.tar.gz'
   gh attestation verify celebi-*.tar.gz --repo vre-hub/escape-cvmfs \
     --signer-workflow vre-hub/escape-cvmfs/.github/workflows/_release.yaml \
     --source-ref refs/heads/main --deny-self-hosted-runners
   ```

   Do not start the timer before this command succeeds.

5. Do a dry run. It prints what the script would do and changes nothing:

   ```bash
   ./sync/cvmfs-sync.sh --dry-run
   ```

6. Install the timer. Edit the user and the path in the service file first.

   ```bash
   sudo cp sync/cvmfs-sync.service sync/cvmfs-sync.timer /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now cvmfs-sync.timer
   ```

7. Watch the first runs:

   ```bash
   systemctl list-timers cvmfs-sync.timer
   journalctl -u cvmfs-sync.service -n 50
   ```

If you cannot use systemd, use cron instead: `*/15 * * * * ~/escape-cvmfs/sync/cvmfs-sync.sh >> ~/cvmfs-sync.log 2>&1`.

The script takes a lock, so a manual run and the timer cannot overlap. The script refuses to run if the clone is not on `main`.

## Who can publish

Anyone who can merge a change to a pin file on `main` can cause a publish to production. Protect it:

- Turn on branch protection for `main`. Require a pull request and a review.
- Use a CODEOWNERS entry for `*/release.env`, `*/latest.env`, `sync/` and `.github/workflows/`.
- Keep `_release.yaml` under the same protection. The node trusts its file name and the `main` branch.

## Use a self-hosted runner later

You can replace the timer with a GitHub runner on the publisher node. The sync script stays the same. The runner only changes what starts it.

**What it adds**
- The publish starts at once after the build. You do not wait for the timer.
- The log of the publish is in the Actions tab.
- A GitHub Environment with required reviewers can ask for one click before each publish. This is a third gate, if you want one.

**What it costs**

A runner on the publisher node runs workflow code with the rights of the repository owner. The repository is public. A mistake in the workflow rules is then a way to publish to production. Follow all of these rules:

1. Run only the build on GitHub-hosted runners. Never build on the node. The node check `--deny-self-hosted-runners` refuses a tarball that a self-hosted runner built.
2. Use the runner for one workflow, `publish.yaml`, that runs `cvmfs-sync.sh`. Put the runner in its own runner group. Allow only that workflow in the group.
3. Start `publish.yaml` only from `workflow_run` of a successful `_release.yaml` on `main`, or by hand. Never from `pull_request`.
4. Use an Environment (`cvmfs-production`) that allows only the `main` branch. Add required reviewers if you want the third gate.
5. In the repository settings, require approval for all outside contributors.
6. Start the runner with `--ephemeral`, as a service account that has only the rights it needs for `cvmfs_server`.
7. The runner connects out to GitHub. Do not open an inbound port.

I recommend that you start with the timer. Change to a runner when you need an immediate publish.

## Test the script

The test uses stub `gh` and `cvmfs_server` commands and changes nothing outside a temporary directory. It needs bash 4, `flock`, `git` and `tar`, so run it on Linux:

```bash
docker run --rm -v "$PWD":/repo:ro almalinux:9 bash -c \
  'dnf install -y -q git tar >/dev/null && bash /repo/sync/test-cvmfs-sync.sh'
```

## Not covered yet

- **`lumi`:** its updater builds files on the node (scripts, `setup.sh`) and copies configuration to `etc/lumi`. The build must produce the full release first.
- **`etc/` files:** `etc/jupyter` and `etc/rucio_ca_certs` are single files. They have no build and no release, so they need a different rule.
- **`script/deploy-mcp.sh`:** the manual deploy for the `mcp` packages stays until they have a `release.env`.

The older updaters in `<package>/utils/` still work.

## Known limits

- The label of a Yuki release uses the Yuki commit only. A new `CELEBI_REF` with the same Yuki commit gives the same release tag and the same label. The build stops. Use a new Yuki commit.
- A release that you removed from CVMFS comes back at the next run, while its pin is in `release.env`. Change the pin first.
- A build from a pull request uses the pin in that pull request. It tests the build only.
- The script does not remove old releases. See `etc/cvmfsdirtab/CATALOGS.md` for the catalogue rules.
- The merge of the first `release.env` files starts the build of every package that has one. It creates the releases for the versions that are on CVMFS now. The node skips them.
