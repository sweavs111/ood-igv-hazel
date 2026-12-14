# IGV as Open OnDemand App

This repo has been forked from [ood-bih-igv](https://github.com/bihealth/ood-bih-igv) and customized for the Hazel HPC cluster at NC State

Launches IGV 2.19.9 in an XFCE desktop on a Hazel compute node (OOD `vnc`
batch_connect template).

## How it works on Hazel

Hazel compute nodes have no VNC server or desktop environment, so the whole
OOD session (VNC setup, `template/script.sh.erb`, cleanup) runs inside one
Apptainer image:

- **Image:** `/usr/local/usrapps/nfcore/backend/igv/igv-ood-desktop-2.19.9.sif`
  (path set in `site_config.hazel`)
- **Recipe:** `container/igv-ood-desktop-2.19.9.def`. It is built with the BRC
  `custom_container_module` pipeline
  (`/rs1/shares/brc/admin/containers/custom_container_module`, `tools/igv-ood-desktop/`),
  which is the build source; keep the copy here in sync.
- Contents: Ubuntu 24.04, TurboVNC 3.3.2 (with a wrapper that drops OOD's
  `-nohttpd` flag), websockify 0.13.0 at `/opt/websockify/run`, XFCE, and IGV
  with its bundled Java 21 at `/opt/igv`.

Rebuild (on the `xfer` partition, which has internet access), then copy the
`.sif` to the image path above with mode 644:

```bash
cd /rs1/shares/brc/admin/containers/custom_container_module
sbatch --export=ALL,GITHUB_URL=https://github.com/igvteam/igv,TOOL_NAME=igv-ood-desktop,DEPLOY=false,PUSH=false \
    apptainer_build.sh
```

## Genomes (no internet on compute nodes)

IGV can't reach igv.org from a compute node, so the app starts it with
per-session preferences that stop every startup download (Google OAuth
config, hosted genome list, default hg38). IGV starts with no genome unless
the **Genome** field on the form is set. Users can also load one with
**Genomes > Load Genome from File**.

Accepted: FASTA (a plain FASTA gets an index created next to it if the folder
is writable), bgzip FASTA with `.fai` + `.gzi`, IGV `.json`. A custom path
is checked when the form is submitted (`submit.yml.erb`): a relative or
missing path, a folder, an unreadable file, a file outside the container's
bind paths, plain gzip, or an unindexed FASTA in a folder the user can't
write to stops the submit, and OnDemand shows the reason on the form. The
job script repeats the main checks (for files that change while the job is
queued) and shows a warning on the desktop.

Sponsored genomes are listed in the file named by `SPONSORED_GENOMES_LIST`
in `site_config.hazel`; the form's Genome dropdown and IGV's **Genomes > Load
Genome from Server** both read it.

## Site settings

Site-specific paths (container image, Apptainer module and bind paths,
sponsored genome location) live in `site_config.hazel` at the app root. It
is gitignored; to set up a new checkout, copy the template and fill in your
paths:

```bash
cp site_config.template site_config.hazel
```

The form, job script and `bin/pre_load_genomes.sh` all fail without it. It
uses plain `KEY="value"` lines so the ERB templates can parse it and bash
scripts can `source` it.

## Usage logging

If `USAGE_LOG` is set in `site_config.hazel`, each session appends one line
to that file when it starts:

```
timestamp|user|group|app|version|slurm_job_id|partition|qos|cores|mem_gb|hours|genome
```

`genome` is `none`, `custom` (the user's own path is not logged) or the
sponsored genome's id. For how long a session ran, use
`sacct -j <slurm_job_id>`. The log must be append-writable by users from
compute nodes (e.g. mode 622 in a 711 directory). Writing to it never stops
a session.

## Deploying to production

Develop in this working copy, test in your OnDemand dev sandbox, then
release with `bin/deploy.sh`, which copies the app to `DEPLOY_DIR` (set in
`site_config.hazel`; on Hazel `/usr/local/usrapps/nfcore/igv`).

1. Test the change in the dev sandbox: copy your working tree there, then
   launch a session and check that it works (and that a line appears in
   the usage log):

   ```bash
   bin/deploy.sh --dev -n   # dry run
   bin/deploy.sh --dev      # sync the working tree to DEV_DEPLOY_DIR
   ```

   `--dev` deploys to `DEV_DEPLOY_DIR` (set in `site_config.hazel`, e.g.
   `~/ondemand/dev/igv`). Unlike a production deploy it copies uncommitted
   edits and untracked (not gitignored) files, and doesn't require a commit
   or push. It still syncs with `rsync --delete`, so point it at a folder
   used only for this (not a git clone you work in).
2. Commit and push:

   ```bash
   git commit -am "Describe the change"
   git push
   ```

3. Preview, then deploy:

   ```bash
   bin/deploy.sh -n   # dry run: list what would change
   bin/deploy.sh      # deploy
   ```

4. Check the result: `.deployed` in the production folder shows the
   deployed commit, date and user:

   ```bash
   cat /usr/local/usrapps/nfcore/igv/.deployed
   ```

Users pick up form changes the next time they open the app; if a change
doesn't show, they can restart their web server (**Help > Restart Web
Server**).

**First deploy only:** OnDemand must be pointed at `DEPLOY_DIR` once, by
linking it into the system apps folder (the same way as the nf-core apps).

**What the script does:** it deploys the committed `HEAD` (not uncommitted
edits) plus your `site_config.hazel`, and leaves out `bin/`, `container/`
and `.gitignore`. It refuses to run if the working tree has uncommitted
changes or `HEAD` isn't pushed (`--force` overrides; `HEAD` is still what
gets deployed). The folder is synced with `rsync --delete`, so it ends up
matching the commit exactly, and any hand edits there are lost. As a
safeguard it won't sync into a non-empty folder that has no `.deployed`
file unless you pass `--init`.

**Rolling back:** there is no backup copy. Deploy the earlier commit
instead (only commits from `0499504` on include `bin/deploy.sh`):

```bash
git checkout <commit>
bin/deploy.sh --force   # a detached HEAD has no upstream, so --force
git checkout master
```

## License

- MIT, see `LICENSE` file.
