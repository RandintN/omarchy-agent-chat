#!/bin/bash
# Holds a conversation with a stand-in for pi, in a Quickshell of its own, off
# screen. Off screen there are no layer surfaces, so a copy of the plugin is
# opened with a plain window in place of the panel. With an argument, also saves
# a picture there.
plugin=$(realpath "$(dirname "$0")/..")
shell="${OMARCHY_PATH:-/usr/share/omarchy}/shell"
[[ -d $shell/Commons ]] && command -v quickshell >/dev/null || { echo "needs quickshell and Omarchy"; exit 1; }

dir=$(mktemp -d)
trap 'kill $server 2>/dev/null; rm -rf "$dir"' EXIT
mkdir -p "$dir/config" "$dir/plugin" "$dir/home/.config/omarchy/defaults" "$dir/bin"
for entry in "$shell"/*; do
  [[ $(basename "$entry") == shell.qml ]] || ln -s "$entry" "$dir/config/"
done
cp -r "$plugin"/*.qml "$plugin"/*.js "$plugin/i18n" "$dir/plugin/"
sed -i -e 's/^  PanelWindow {/  FloatingWindow {\n    implicitWidth: 860\n    implicitHeight: 720/' \
  -e '/^    \(WlrLayershell\.\|exclusionMode:\|anchors {\)/d' "$dir/plugin/Chat.qml"
cp "$plugin/tests/load.qml" "$dir/config/shell.qml"
echo pi >"$dir/home/.config/omarchy/defaults/agent"
echo "PATH=$dir/bin:\$PATH" >"$dir/home/.bash_profile"
sed "s|@DIR@|$dir|" "$plugin/tests/agent.py" >"$dir/bin/pi"
chmod +x "$dir/bin/pi"

# Hears of any image the chat tries to load.
python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self): open(sys.argv[1] + "/requests", "a").write(self.path + "\n"); self.send_error(404)
    def log_message(self, *a): pass
server = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1] + "/port", "w").write(str(server.server_port))
server.serve_forever()' "$dir" &
server=$!
for _ in {1..50}; do [[ -s $dir/port ]] && break; sleep .05; done

env -u HYPRLAND_INSTANCE_SIGNATURE HOME="$dir/home" XDG_CONFIG_HOME="$dir/home/.config" PLUGIN="$dir/plugin" PICTURE="${1:-}" \
  QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software QT_QPA_PLATFORMTHEME= QT_STYLE_OVERRIDE= \
  timeout 15 quickshell -p "$dir/config" --no-color >"$dir/log" 2>&1 </dev/null
[[ ! -e $dir/requests ]] || { echo "FAIL loaded an image: $(cat "$dir/requests")"; exit 1; }
if grep -q "RESULT ok" "$dir/log" && ! grep -qE "FAIL|Chat\.qml.*(Error|non-existent|loop)" "$dir/log"; then
  echo ok
else
  grep -vE "INFO|qmlscanner" "$dir/log"
  exit 1
fi
