# CVMFS catalogue management for sw.escape.eu

This runbook is for CVMFS publishers. It tells you how to keep the catalogues of `sw.escape.eu` small.

## Why this matters

A CVMFS repository stores its file list in catalogues. A catalogue with more than 200,000 entries causes this warning at publish time:

```
WARNING: catalog at / has more than 200000 entries
```

One release of Yuki has about 44,000 entries. Each new release adds entries to the catalogue that holds it. The root catalogue reached 345,096 entries on 30 November 2026.

A nested catalogue holds one directory tree. A client loads a nested catalogue only when it enters that tree. A small catalogue also speeds up the first access.

## How the repository is set up

- Each release has its own nested catalogue. The path is `/<package>/<version>`.
- Yuki has a second nested catalogue for RabbitMQ: `/yuki/<version>/lib/rabbitmq`.
- The file `.cvmfsdirtab` at the repository root defines these catalogues. The source is `cvmfsdirtab` in this directory.
- `lumi/` and `etc/` stay in the root catalogue. They are small.
- Autocatalogues are off (`CVMFS_AUTOCATALOGS=false`). Test them on a staging repository before you turn them on.

## Update the dirtab

Do this when you change the file `cvmfsdirtab`.

1. Log in to the publisher node.
2. Go to this directory in a clone of the repository.
3. Run the updater:

   ```bash
   ./cvmfsdirtab-updater.sh
   ```

The script shows the difference first. It stops if the file is already up to date. If a step fails, it aborts the transaction. At the end, it lists the nested catalogues.

## Add a new package

1. Add one line to `cvmfsdirtab`:

   ```
   /<package>/*
   ```

2. Run `./cvmfsdirtab-updater.sh`.
3. Deploy the package with its own updater.

The dirtab creates a catalogue only for a directory that exists at publish time. A release that you deployed before you added the line does not get a catalogue until the next publish. The next publish creates it.

Add a package to the list when one release has more than about 10,000 entries. Do not add a package with fewer than 1,000 entries per release. The extra catalogue costs more than it saves.

## Check the catalogues after you deploy a release

1. List the catalogues:

   ```bash
   cvmfs_server list-catalogs sw.escape.eu
   ```

   Each release must appear as its own catalogue.

2. Run `cvmfs_server list-catalogs -h`. Use the option that shows entry counts.
3. Make sure no catalogue has more than 150,000 entries.

If the new release is not in the list, check these items:

- The pattern in `/cvmfs/sw.escape.eu/.cvmfsdirtab` must match its path.
- The release must exist in the repository when you publish.

If the pattern does not match, correct `cvmfsdirtab`, run the updater, and publish again.

## Remove an old release

Each release that stays in the repository keeps its entries. Remove a release that nobody uses.

1. Make sure no user depends on the release.
2. Make sure `latest` does not point to it.
3. Run the removal in one transaction:

   ```bash
   cvmfs_server transaction sw.escape.eu
   rm -rf /cvmfs/sw.escape.eu/<package>/<version>
   cvmfs_server publish sw.escape.eu
   ```

The publish removes the nested catalogue of the release. Garbage collection frees the data only if it is on. To check, run:

```bash
grep GARBAGE /etc/cvmfs/repositories.d/sw.escape.eu/server.conf
```

## Open decision

No rule exists yet for the number of releases to keep for each package. Decide the rule before you remove any release. A proposal: keep the latest three releases and each release that a user has pinned.

## Where the data came from

The catalogue list of 30 November 2026 showed 14 nested catalogues, one for each release. They were: `atlasopenmagic` (2), `rucio-jupyterlab` (5), `rucio` (3), `reana` (1), `pi` (1), `yuki` (1, with RabbitMQ), and `celebi` (1).
