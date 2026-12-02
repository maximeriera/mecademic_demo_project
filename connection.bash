#!/usr/bin/env bash
CHECK="http://connectivitycheck.gstatic.com/generate_204"
TRIGGER="http://www.msftconnecttest.com/redirect"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64)"
JAR=$(mktemp)
trap 'rm -f "$JAR" "$JAR.html"' EXIT

online() {
  [ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$CHECK")" = "204" ]
}

online && { echo "Already online."; exit 0; }

# 1. Follow the redirect to the splash page; keep the HTML and final URL
SPLASH=$(curl -sL -m 10 -A "$UA" -c "$JAR" -b "$JAR" \
              -o "$JAR.html" -w '%{url_effective}' "$TRIGGER")

case "$SPLASH" in
  *network-auth.com*) echo "Splash page: ${SPLASH%%\?*}" ;;
  *) echo "Not a Meraki portal: $SPLASH"; exit 1 ;;
esac

# 2. Find the grant link in the page (or build it from the splash URL)
GRANT=$(grep -oiE '(href|action)="[^"]*grant[^"]*"' "$JAR.html" \
        | head -1 | sed -E 's/^[^"]*"//; s/"$//; s/&amp;/\&/g')

if [ -z "$GRANT" ]; then
  GRANT="${SPLASH%%\?*}"; GRANT="${GRANT%/}/grant?${SPLASH#*\?}"
elif [[ "$GRANT" == /* ]]; then
  GRANT="$(echo "$SPLASH" | grep -oE '^https?://[^/]+')$GRANT"   # make relative link absolute
fi

# 3. Open it
echo "Opening grant link..."
curl -sL -m 10 -A "$UA" -c "$JAR" -b "$JAR" -o /dev/null "$GRANT"

sleep 2
if online; then echo "Online!"; else echo "Still blocked."; exit 1; fi
