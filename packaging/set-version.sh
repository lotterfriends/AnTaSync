#!/bin/sh
# In a build for a tag such as v1.2.0, gives the app the version 1.2.0. Android needs a number that grows, too.
set -eu
cd "$(dirname "$0")/.."

[ "${GITHUB_REF_TYPE:-}" = tag ] || exit 0
version=${GITHUB_REF_NAME#v}
if ! echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "::error::The tag $GITHUB_REF_NAME is not a version such as v1.2.0."
  exit 1
fi
sed -i.bak "s/^version: .*/version: $version+$GITHUB_RUN_NUMBER/" app/pubspec.yaml
grep '^version:' app/pubspec.yaml
