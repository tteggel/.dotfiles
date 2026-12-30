# The URL selects an owner. Choose the individual repository on GitHub.
if [[ ! ${1:-} =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$ || ${1##*/} == . || ${1##*/} == .. ]]; then
  echo "Usage: gh-sandbox-token <owner/repository>"
  exit 1
fi

owner=${1%%/*}
name="Sandbox-${1##*/}"
URL="https://github.com/settings/personal-access-tokens/new?name=${name:0:40}&target_name=$owner&expires_in=30&contents=write"

echo "Open this link in your browser:"
echo "$URL"
echo "Choose Only select repositories and select only $1 before generating the token."
