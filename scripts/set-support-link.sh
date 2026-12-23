#!/bin/zsh
# Puts your Lemon Squeezy "pay what you want" checkout link in the app, the website and the README.
# Usage: ./scripts/set-support-link.sh https://yourstore.lemonsqueezy.com/buy/1a2b3c4d-...
set -euo pipefail
url=${1:-}
[[ $url == https://*.lemonsqueezy.com/buy/* ]] || { echo "Give the product's checkout link (Products → Share), like https://yourstore.lemonsqueezy.com/buy/…" >&2; exit 2; }
[[ $url == *REPLACE-ME* ]] && { echo "That's still the placeholder." >&2; exit 2; }
cd "$(dirname "$0")/.."
config=RamCleanCore/Sources/RamCleanCore/Licensing/ProductConfig.swift
export PLACEHOLDER='https://REPLACE-ME.lemonsqueezy.com/buy/REPLACE-ME' URL="$url"
# In ProductConfig only the supportURL line changes; the checkout link for a paid version stays as it is.
perl -0pi -e 's|supportURL: URL\(string: "\Q$ENV{PLACEHOLDER}\E"\)!\n    \)|supportURL: URL(string: "$ENV{URL}")!\n    )|' $config
grep -qF "supportURL: URL(string: \"$url\")" $config || { echo "Couldn't find the supportURL placeholder in $config" >&2; exit 1; }
perl -pi -e 's|\Q$ENV{PLACEHOLDER}\E|$ENV{URL}|g' site/index.html README.md
# The README keeps the line hidden in a comment until there's a real link; show it now.
perl -pi -e 's|^<!-- support-link \(scripts/set-support-link\.sh shows it\): (.*) -->$|$1|' README.md
if grep -q REPLACE-ME site/index.html README.md; then echo "A placeholder is still left in site/index.html or README.md" >&2; exit 1; fi
echo "Set in $config, site/index.html and README.md. Rebuild with ./scripts/build.sh --universal."
