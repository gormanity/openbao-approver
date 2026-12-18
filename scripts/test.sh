#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/swift-cache"
case "${1:-all}" in
  all|swift|python) ;;
  *) echo "Usage: $0 [swift|python]" >&2; exit 2 ;;
esac
if [[ "${1:-all}" != python ]]; then
  swift test --disable-sandbox --cache-path "$PWD/.build/cache" --config-path "$PWD/.build/config" --security-path "$PWD/.build/security" --manifest-cache local
fi
if [[ "${1:-all}" != swift ]]; then
  /usr/bin/python3 -B -m unittest discover -s Tests/Python -v
fi
