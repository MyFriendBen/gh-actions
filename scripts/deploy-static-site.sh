#!/usr/bin/env bash
#
# Publish an already-built single-page app to a static site's S3 bucket and
# CloudFront distribution. Building is the caller's job (each app builds differently).
#
# Usage:
#   MFB_DEPLOY_CONFIG='<json>' scripts/deploy-static-site.sh <site> <build-dir> [--immutable-dir <dir>]
#
# Examples:
#   scripts/deploy-static-site.sh screener ../benefits-calculator/build                    # Create React App
#   scripts/deploy-static-site.sh tax-calc ../co-tax-credit-calculator/build --immutable-dir assets   # Vite
#
# --immutable-dir is the directory inside the build whose file names contain a content
# hash (default: static). Those files are cached for a year.
#
# Upload order keeps the site consistent: hashed assets first, then other files, then
# index.html (never cached) last. Old hashed assets are kept so browsers still holding
# the previous index.html keep working.
#
# Requires: aws (with credentials for the environment), jq.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  sed -n '6,11p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

IMMUTABLE_DIR="static"
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --immutable-dir)
      [[ $# -ge 2 ]] || usage
      IMMUTABLE_DIR="$2"
      shift
      ;;
    -h | --help) usage ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
[[ ${#ARGS[@]} -eq 2 ]] || usage
SITE="${ARGS[0]}"
BUILD_DIR="$(cd "${ARGS[1]}" && pwd)"

require_tools aws jq
load_deploy_config

SITE_JSON="$(config --arg s "$SITE" '.static_sites[$s] // empty')"
[[ -n "$SITE_JSON" ]] || die "no static site named $SITE in the deploy config"
BUCKET="$(jq -r .bucket_name <<<"$SITE_JSON")"
DISTRIBUTION_ID="$(jq -r .distribution_id <<<"$SITE_JSON")"
DOMAIN="$(jq -r .domain_name <<<"$SITE_JSON")"

[[ -f "$BUILD_DIR/index.html" ]] || die "$BUILD_DIR/index.html not found; build the site first"

echo "  Environment: $(config -r .environment)"
echo "  Build:       $BUILD_DIR"
echo "  Bucket:      s3://$BUCKET"
echo "  Site:        https://$DOMAIN"
echo

if [[ -d "$BUILD_DIR/$IMMUTABLE_DIR" ]]; then
  echo "Uploading hashed assets from $IMMUTABLE_DIR/ (cached for a year)..."
  aws s3 sync "$BUILD_DIR/$IMMUTABLE_DIR" "s3://$BUCKET/$IMMUTABLE_DIR" \
    --cache-control "public, max-age=31536000, immutable" --only-show-errors
else
  echo "No $IMMUTABLE_DIR/ directory in the build; nothing is cached long-term."
fi

echo "Uploading other files (cached for 5 minutes)..."
aws s3 sync "$BUILD_DIR" "s3://$BUCKET" \
  --exclude "$IMMUTABLE_DIR/*" --exclude "index.html" --delete \
  --cache-control "public, max-age=300" --only-show-errors

echo "Uploading index.html (never cached)..."
aws s3 cp "$BUILD_DIR/index.html" "s3://$BUCKET/index.html" \
  --cache-control "no-cache" --content-type "text/html; charset=utf-8" --only-show-errors

echo "Invalidating the CloudFront cache..."
INVALIDATION_ID="$(aws cloudfront create-invalidation --distribution-id "$DISTRIBUTION_ID" \
  --paths "/*" --query Invalidation.Id --output text)"
aws cloudfront wait invalidation-completed --distribution-id "$DISTRIBUTION_ID" --id "$INVALIDATION_ID"

echo
echo "Published: https://$DOMAIN"
