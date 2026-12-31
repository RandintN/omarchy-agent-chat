#!/bin/bash
# Runs qmllint, leaving out what it cannot know about Omarchy's own modules.
cd "$(dirname "$0")/.." || exit 1
shell="${OMARCHY_PATH:-/usr/share/omarchy}/shell"
lint=$(command -v qmllint || echo /usr/lib/qt6/bin/qmllint)
[[ -x $lint && -d $shell/Commons ]] || { echo "needs qmllint and Omarchy"; exit 1; }

modules=$(mktemp -d)
trap 'rm -rf "$modules"' EXIT
mkdir "$modules/qs"
ln -s "$shell/Commons" "$modules/qs/Commons"
ln -s "$shell/Ui" "$modules/qs/Ui"

found=$("$lint" -I "$modules" ./*.qml 2>&1 | grep -E '^(Warning|Error)' \
  | grep -vE 'type "?(QObject|QJSPrimitiveValue)|Unqualified access|PanelWindow is not creatable|is not creatable|hoisted to function scope|importing module "qs\.')
[[ -z $found ]] || { echo "$found"; exit 1; }
echo ok
