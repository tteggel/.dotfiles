# Each login opens in Windows Chrome's bookcreator.dev profile, regardless of
# which profile had focus last. Rex panes set BROWSER to rex-open, which can only
# reach the default browser.
export BROWSER=open-browser CHROME_PROFILE=bookcreator.dev
# On Linux gcloud launches a browser only when DISPLAY or a Wayland or Mir
# socket is set, and otherwise prints a link and asks for a pasted code. The
# Rex service has none of them; :0 is WSLg's. Nothing here talks to X.
export DISPLAY="${DISPLAY:-:0}"

gcloud auth login
gcloud auth application-default login
firebase login --reauth
echo "Reauth complete."
