#!/usr/bin/env bash
set -euo pipefail

mode="${1:-format}"

if command -v pnpm > /dev/null 2>&1; then
  if [ "$mode" = "check" ]; then
    pnpm run format:check
    pnpm run lint:markdown
  else
    pnpm run format
  fi
fi

swift_paths=()
[ -d Packages/RoomTwinCore ] && swift_paths+=(Packages/RoomTwinCore)
[ -d Apps/RoomTwin-iOS/Sources ] && swift_paths+=(Apps/RoomTwin-iOS/Sources)

if [ "${#swift_paths[@]}" -gt 0 ] && xcrun --find swift-format > /dev/null 2>&1; then
  if [ "$mode" = "check" ]; then
    xcrun swift-format lint --strict --configuration .swift-format --recursive "${swift_paths[@]}"
  else
    xcrun swift-format format --in-place --configuration .swift-format --recursive "${swift_paths[@]}"
  fi
fi

cxx_files=()
while IFS= read -r file; do
  cxx_files+=("$file")
done < <(find Packages Apps -type f \( -name '*.hpp' -o -name '*.cpp' -o -name '*.metal' \) -not -path '*/.build/*' 2> /dev/null || true)

if [ "${#cxx_files[@]}" -gt 0 ] && command -v clang-format > /dev/null 2>&1; then
  if [ "$mode" = "check" ]; then
    clang-format --dry-run --Werror "${cxx_files[@]}"
  else
    clang-format -i "${cxx_files[@]}"
  fi
fi
