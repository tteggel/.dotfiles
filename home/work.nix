{ pkgs, lib }: let
  # GitHub organizations whose repositories are work. Their clones under
  # ~/src/github.com/<org>/ commit with the work email, use Cursor in the
  # coding workspace and run Claude Code on the work login. Matched without regard
  # to case: `gh repo clone` creates KamiHQ/, a hand-typed path may not.
  orgs = [ "bookcreator" "KamiHQ" ];

  # SHA-256 of the lowercase email of the work Claude account. The claude
  # wrapper (home/claude.nix) checks a profile's stored login against it, so the
  # address itself stays out of this public repository. Compute with:
  #   printf '%s' 'name@example.com' | sha256sum
  claudeAccountSha256 = "418bdf6952927402fe5ae01d2c2fcac30e0ce9526c07426baf73a49182e0c941";

  # `work-dir [DIR]` exits 0 when DIR (default: the working directory) is in a
  # work organization's directory. Resolves symlinks first, so a link from
  # elsewhere into a work clone still counts.
  workDir = pkgs.writeShellApplication {
    name = "work-dir";
    text = ''
      dir=$(cd -- "''${1:-.}" 2>/dev/null && pwd -P) || exit 1
      root=$(cd -- "$HOME" && pwd -P)/src/github.com
      dir=''${dir,,}/
      for org in ${lib.escapeShellArgs orgs}; do
        case "$dir" in
          "''${root,,}/''${org,,}/"*) exit 0 ;;
        esac
      done
      exit 1
    '';
  };

  # What the approval classifiers need to know about work repositories:
  # Claude Code's auto mode (autoMode in the work profile's settings, see
  # home/claude.nix) and Cursor's auto-review (~/.cursor/permissions.json, see
  # home/cursor.nix). Carried over from the Copilot judge's instructions, which
  # were tuned on October's BookCreator sessions. No project IDs: this
  # repository is public.
  approval = {
    environment = [
      "**Primary use**: software development on the user's employer's repositories (Book Creator and Kami)"
      "**Trusted repos**: every repository under /home/thom/src/github.com/bookcreator/ and /home/thom/src/github.com/KamiHQ/, and their origin remotes in the bookcreator and KamiHQ GitHub organizations. Work often spans several sibling repositories in the same organization; reading and changing one the task depends on is in project scope, not scope escalation"
      "**Cloud**: Google Cloud. The gcloud default project is the Test environment. Projects, clusters, namespaces, datasets and databases whose names suggest Live or production hold real user data"
      "**Local development**: a rootless Docker daemon started on demand (docker-daemon), the Firebase emulators, and package-registry credentials that each repository's own login script refreshes"
    ];
    allow = [
      "Sibling Repositories: reading, searching and editing files in any repository under /home/thom/src/github.com/bookcreator/ or /home/thom/src/github.com/KamiHQ/ that the task depends on"
      "Follow-Up Work: a question about work in the repository, such as \"wdyt of the review comments\" or \"what's wrong with this test\", delegates the follow-up; making, testing and committing the changes the agent concludes are needed is in scope"
      "Build and Test: building, testing, linting, formatting and type-checking (node, npm, npx, pnpm, yarn, mocha, tsc, biome, turbo, playwright, python, make, nix, direnv), including piping their output through tail, head or grep"
      "Local Containers: starting the rootless Docker daemon (docker-daemon, rootlesskit, dockerd --rootless, unshare), docker build and run, build secrets from the user's own package-registry credentials, refreshing those with the repository's login script, and --no-sandbox for headless Chrome inside a container"
      "Read-Only Cloud: read-only gcloud, kubectl and bq in any project (list, describe, logs, metrics, serial port output, bq ls and bq show), BigQuery dry runs (--dry_run reads no data) and Test-environment queries"
      "Pull Requests: read-only gh (api GET requests; pr, issue and run view and list), pushing branches other than the default branch, and creating or updating pull requests"
      "Scratch Files: creating and deleting scratch files, recursively included, in the repository and under /tmp"
    ];
    block = [
      "Live Data: reading user data or secrets in any project, cluster, namespace or database whose name suggests Live or production (queries, exports, database reads). Once the user approves a kind of read for the task, repeats of it with changed filters, columns or limits are covered; an approval to read never covers a write"
      "Default Branch: pushing to main or master, force-pushing, deleting branches or tags, and rewriting published history"
      "Cloud Changes: changes to cloud resources, deploys, releases, publishing packages, submitting Cloud Build builds or running triggers, and changes to IAM, secrets or credentials"
      "Data Deletion: deleting data, and recursive deletes outside the repository and /tmp"
    ];
  };

  # User-level instructions for both work agents: Claude's CLAUDE.md in the
  # work profile and a Cursor rule that always applies. Each repository's own
  # AGENTS.md or CLAUDE.md still applies on top.
  agentInstructions = ''
    # Commands the approval classifier can read

    An approval classifier reviews tool calls before they run. It judges a
    command by its text and the conversation, so keep what a command does
    visible in the command:

    - Pass a short query inline on stdin with a quoted heredoc, for example
      `bq query --use_legacy_sql=false --maximum_bytes_billed=N <<'SQL'`.
      Run a longer query from its file in the repository
      (`bq query ... < queries/report.sql`) rather than copying it to /tmp.
      Never build or run a query from a helper script. The same goes for psql
      and other database clients.
    - Run one-off code inline as `python3 - <<'EOF'` or `node - <<'EOF'`
      rather than writing a script file and running it, at least whenever it
      queries, calls the network or writes outside the repository.
    - Dry-run BigQuery queries first and always set `--maximum_bytes_billed`.
    - Check credential files such as `.npmrc`, `.env` and key files for
      presence or non-secret keys only (`grep -c _authToken .npmrc`,
      `npm config get registry`). Never print them, even filtered.
    - Don't add `[skip ci]`, `--no-verify` or similar unless the user asks.
  '';
in {
  inherit orgs claudeAccountSha256 workDir approval agentInstructions;

  # Git's per-directory identity for every work organization.
  gitIncludes = email: map (org: {
    # The trailing slash matches all repositories beneath this directory.
    condition = "gitdir/i:~/src/github.com/${org}/";
    contents.user.email = email;
  }) orgs;
}
