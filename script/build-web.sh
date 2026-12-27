#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
npm --prefix web run build
rm -rf priv/static
mkdir -p priv/static
cp -R web/dist/. priv/static/
