#!/usr/bin/env bash
# Install dubx to a per-user prefix and ensure ~/.local/bin is on PATH.
set -euo pipefail

APP=dubx
PREFIX="${PREFIX:-${XDG_DATA_HOME:-$HOME/.local/share}/dlang-supplemental/$APP}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
SKIP_PATH="${SKIP_PATH:-0}"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
candidates=(
  "$here/$APP"
  "$(dirname "$here")/$APP"
  "$(pwd)/$APP"
)
src=""
for c in "${candidates[@]}"; do
  if [[ -f "$c" ]]; then src="$c"; break; fi
done
if [[ -z "$src" ]]; then
  echo "error: $APP binary not found next to this script, repo root, or cwd" >&2
  exit 1
fi

mkdir -p "$PREFIX" "$BIN_DIR" "$BIN_DIR/auto" "$BIN_DIR/.osh-shims"
install -m 755 "$src" "$PREFIX/$APP"
if [[ -f "$(dirname "$src")/LICENSE" ]]; then
  cp "$(dirname "$src")/LICENSE" "$PREFIX/LICENSE"
fi
ln -sfn "$PREFIX/$APP" "$BIN_DIR/$APP"
cat >"$BIN_DIR/.osh-shims/$APP.shim.kdl" <<EOF
shim version=1 {
    command "$APP"
    target "$PREFIX/$APP"
    owner "$APP"
    package "dlang-supplemental.$APP"
    working-dir "inherit"
}
EOF

cat >"$PREFIX/uninstall.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
PREFIX="$PREFIX"
BIN_DIR="$BIN_DIR"
APP="$APP"
rm -f "\$BIN_DIR/\$APP" "\$BIN_DIR/.osh-shims/\$APP.shim.kdl"
rm -rf "\$PREFIX"
echo "Removed \$PREFIX and SH-4 shim \$BIN_DIR/\$APP"
echo "Open a new shell if the command is still hashed."
EOF
chmod +x "$PREFIX/uninstall.sh"

echo "Installed: $PREFIX/$APP"
echo "Symlink:   $BIN_DIR/$APP"
"$PREFIX/$APP" version || true

if [[ "$SKIP_PATH" != "1" ]]; then
  case "${PATH}:" in
    "$BIN_DIR:$BIN_DIR/auto:"*)
      echo "PATH already has $BIN_DIR and $BIN_DIR/auto at top priority."
      ;;
    *)
      echo ""
      case ":${PATH:}:" in
        *":$BIN_DIR:"*|*":$BIN_DIR/auto:"*)
          echo "Detected unprioritized shim directory in PATH (not at positions 0 and 1)."
          ;;
      esac
      echo "Place $BIN_DIR and $BIN_DIR/auto at top of PATH for this shell:"
      echo "  bash/zsh:  export PATH=\"$BIN_DIR:$BIN_DIR/auto:\$PATH\""
      echo "  fish:      fish_add_path --prepend --move \"$BIN_DIR/auto\" \"$BIN_DIR\""
      echo "  nushell:   \$env.PATH = (\$env.PATH | where { |p| \$p != '$BIN_DIR' and \$p != '$BIN_DIR/auto' } | prepend ['$BIN_DIR' '$BIN_DIR/auto'])"
      echo "  pwsh:      \$env:Path = '$BIN_DIR;$BIN_DIR/auto;' + \$env:Path"
      ;;
  esac
fi

echo ""
echo "dubx routes to backends on PATH (install separately):"
echo "  - redub (or dub) for builds"
echo "  - dub-publish for registry ops"
echo "Check: dubx which"
echo "Uninstall: $PREFIX/uninstall.sh"
