#!/usr/bin/env bash
# Replaces the server on a web host with Phusion Passenger (for example Plesk) over FTP, and restarts it.
#
#   packaging/server/deploy-ftp.sh server/dist/antasync-server.cjs
#
# The file is uploaded under another name first and only takes the place of the old one when it is complete.
# The old one is kept as <file>.prev. To go back, give it its old name and restart the app.
#
# Settings, from the environment:
#   FTP_HOST, FTP_USER, FTP_PASSWORD
#   FTP_REMOTE_DIR    folder of the app, seen from where the FTP login starts
#   FTP_REMOTE_FILE   startup file of the app (antasync-server.cjs)
#   FTP_PORT          (21)
#   FTP_VERIFY_CERT   false accepts a self-signed certificate
#   FTP_INSECURE      true uses FTP without TLS, and sends the password in the clear
#   APP_URL           address of the server, to check that it answers after the restart
set -euo pipefail

fail() {
  echo "${GITHUB_ACTIONS:+::error::}$1" >&2
  exit 1
}

bundle=${1:?Usage: $0 <antasync-server.cjs>}
[ -s "$bundle" ] || fail "$bundle is missing."
for name in FTP_HOST FTP_USER FTP_PASSWORD FTP_REMOTE_DIR; do
  [ -n "${!name-}" ] || fail "$name is not set."
done
file=${FTP_REMOTE_FILE:-antasync-server.cjs}
dir=${FTP_REMOTE_DIR#/}
dir=${dir%/}
url="ftp://$FTP_HOST:${FTP_PORT:-21}/${dir:+$dir/}"

# In a file, so that the password does not show up in the list of processes.
config=$(mktemp)
trap 'rm -f "$config"' EXIT
login="$FTP_USER:$FTP_PASSWORD"
login=${login//\\/\\\\}
printf 'user = "%s"\n' "${login//\"/\\\"}" > "$config"

ftp=(curl --config "$config" --fail --silent --show-error --connect-timeout 20 --retry 2)
if [ "${FTP_INSECURE-}" = true ]; then
  echo "${GITHUB_ACTIONS:+::warning::}FTP without TLS: the password is sent in the clear."
else
  ftp+=(--ssl-reqd)
  [ "${FTP_VERIFY_CERT-}" != false ] || ftp+=(--insecure)
fi

echo "Uploading $file"
"${ftp[@]}" --upload-file "$bundle" "$url$file.uploading"
size=$(stat -c %s "$bundle")
remote=$("${ftp[@]}" --head "$url$file.uploading" | tr -d '\r' | awk -F': ' 'tolower($1) == "content-length" { print $2 }')
[ "$remote" = "$size" ] || fail "The upload has ${remote:-unknown} instead of $size bytes. The old server is still in place."

# The asterisk lets a command fail, because there is nothing to put aside the first time.
"${ftp[@]}" --list-only "$url" --output /dev/null \
  --quote "-*DELE $file.prev" --quote "-*RNFR $file" --quote "-*RNTO $file.prev" \
  --quote "-RNFR $file.uploading" --quote "-RNTO $file"
"${ftp[@]}" --ftp-create-dirs --upload-file /dev/null "${url}tmp/restart.txt"
echo "Replaced $file, the old one is $file.prev."

if [ -z "${APP_URL-}" ]; then
  echo "${GITHUB_ACTIONS:+::notice::}Set APP_URL to check that the server answers after an update."
  exit 0
fi
# Passenger looks for restart.txt only every few seconds, and before that the old server would answer.
sleep "${RESTART_DELAY:-15}"
for _ in $(seq 1 20); do
  if curl --fail --silent --max-time 30 "${APP_URL%/}/v1/health" | grep -q '"antasync"'; then
    echo "The server answers."
    # Then its data may be public as well, and a page of the web host can hide the homepage.
    if curl --fail --silent --max-time 30 --output /dev/null "${APP_URL%/}/$file"; then
      echo "${GITHUB_ACTIONS:+::warning::}The web server delivers the folder of the app: ${APP_URL%/}/$file can be downloaded. Choose an empty folder as document root, see the README."
    fi
    exit 0
  fi
  sleep 3
done
fail "The server does not answer at ${APP_URL%/}/v1/health. Look into its log. To go back, rename $file.prev to $file and restart the app."
