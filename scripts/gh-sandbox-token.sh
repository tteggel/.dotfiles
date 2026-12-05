# Prints, and tries to open, a pre-filled page for a fine-grained PAT scoped
# to one repository.
if [ -z "${1:-}" ]; then
  echo "Usage: gh-sandbox-token <owner/repository>"
  exit 1
fi

uri() { jq -rn --arg v "$1" '$v | @uri'; }

# Full read/write for standard dev operations: contents, metadata, issues,
# pull_requests, workflows.
URL="https://github.com/settings/personal-access-tokens/new?name=$(uri "Sandbox-$1")&description=Generated+for+sandbox&expires_in=30&repository_selection=selected&repositories=$(uri "$1")&contents=write&metadata=read&issues=write&pull_requests=write&workflows=write"

echo "Generated URL for fine-grained PAT creation:"
echo ""
echo "$URL"
echo ""

# xdg-open is the profile's shim onto open-browser (home/base.nix).
echo "Opening browser..."
xdg-open "$URL" || echo "Could not open a browser. Please copy and paste the URL above."
