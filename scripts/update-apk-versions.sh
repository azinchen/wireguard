#!/bin/sh
# shellcheck shell=sh
# scripts/update-apk-versions.sh
# This script extracts package names and versions from a specified Dockerfile,
# checks for updates and updates the Dockerfile if necessary.
#
# Versions come from Alpine's own package index (APKINDEX.tar.gz, the file apk
# reads), downloaded for the Dockerfile's Alpine branch from the main and the
# community repository of every architecture the image is published for. A new
# version is taken only when all architectures have it, so a pin never points
# at a version one platform cannot install yet.
#
# Usage: ./scripts/update-apk-versions.sh <path/to/Dockerfile>
# If no argument is provided, it defaults to "Dockerfile" in the current directory.
# Environment:
#   APK_ARCHES     Alpine architectures to check, space separated. Default: the
#                  published platforms, read from PLATFORMS in the build workflow,
#                  which is the one place that says what gets built.
#   APK_PLATFORMS_FILE  That workflow. Default: .github/workflows/ci-build-deploy.yml
#                  next to this script's directory.
#   APK_MIRROR     Alpine mirror. Default: https://dl-cdn.alpinelinux.org/alpine

set -eu

DOCKERFILE="${1:-Dockerfile}"
APK_MIRROR="${APK_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"
APK_PLATFORMS_FILE="${APK_PLATFORMS_FILE:-$(dirname "$0")/../.github/workflows/ci-build-deploy.yml}"

# Alpine's name for a Docker platform (linux/arm/v7 -> armv7).
# The same platforms the Dockerfile maps to an s6-overlay build.
alpine_arch() {
    case "$1" in
        linux/386)      echo x86 ;;
        linux/amd64)    echo x86_64 ;;
        linux/arm/v6)   echo armhf ;;
        linux/arm/v7)   echo armv7 ;;
        linux/arm64|linux/arm64/v8) echo aarch64 ;;
        linux/ppc64le)  echo ppc64le ;;
        linux/riscv64)  echo riscv64 ;;
        linux/s390x)    echo s390x ;;
        *)  echo "Error: no Alpine architecture known for platform '$1'" >&2
            return 1 ;;
    esac
}

if [ -z "${APK_ARCHES:-}" ]; then
    if [ ! -f "$APK_PLATFORMS_FILE" ]; then
        echo "Error: '$APK_PLATFORMS_FILE' not found; set APK_ARCHES"
        exit 1
    fi
    platforms=$(sed -n -E 's/^[[:space:]]*PLATFORMS:[[:space:]]*"?([^"#]+)"?.*$/\1/p' "$APK_PLATFORMS_FILE" | head -n1 | tr ',' ' ')
    if [ -z "$platforms" ]; then
        echo "Error: no PLATFORMS list in '$APK_PLATFORMS_FILE'; set APK_ARCHES"
        exit 1
    fi
    APK_ARCHES=""
    for platform in $platforms; do
        APK_ARCHES="$APK_ARCHES $(alpine_arch "$platform")"
    done
    APK_ARCHES=${APK_ARCHES# }
    echo "Published platforms: $platforms"
fi
echo "Alpine architectures: $APK_ARCHES"

if [ ! -f "$DOCKERFILE" ]; then
  echo "Error: Dockerfile not found at '$DOCKERFILE'"
  exit 1
fi

# --- 1. Extract Alpine Version from Dockerfile ---
# Read the ALPINE_VERSION ARG (the FROM lines reference alpine:${ALPINE_VERSION}).
ALPINE_VERSION_FULL=$(grep -E '^ARG[[:space:]]+ALPINE_VERSION=' "$DOCKERFILE" | head -n1 | sed -E 's/.*ALPINE_VERSION=([^[:space:]]+).*/\1/')
if [ -z "$ALPINE_VERSION_FULL" ]; then
  echo "Error: could not determine ALPINE_VERSION from '$DOCKERFILE'"
  exit 1
fi
ALPINE_BRANCH=$(echo "$ALPINE_VERSION_FULL" | cut -d. -f1,2)
echo "Using Alpine branch version: $ALPINE_BRANCH"

# --- 2. Extract Package List from Dockerfile ---
joined_content=$(sed ':a;N;$!ba;s/\\\n/ /g' "$DOCKERFILE")
package_lines=$(echo "$joined_content" | grep -oP 'apk --no-cache --no-progress add\s+\K[^&]+')
packages=$(echo "$package_lines" | tr ' ' '\n' | sed '/^\s*$/d' | sort -u)

echo "Found packages in $DOCKERFILE:"
echo "$packages"
echo

# --- 3. Download the package indexes ---
# One file per architecture, lines "<name> <version>", main before community.
# A missing index is an error: carrying on would leave the pins as they are and
# report success, which for a new Alpine branch means a Dockerfile that cannot build.
INDEX_DIR=$(mktemp -d)
trap 'rm -rf "$INDEX_DIR"' EXIT

for arch in $APK_ARCHES; do
    : > "$INDEX_DIR/$arch"
    for repo in main community; do
        url="${APK_MIRROR}/v${ALPINE_BRANCH}/${repo}/${arch}/APKINDEX.tar.gz"
        if ! curl -fsS --retry 3 --max-time 120 -o "$INDEX_DIR/index.tar.gz" "$url"; then
            echo "Error: cannot download $url"
            exit 1
        fi
        tar -xzOf "$INDEX_DIR/index.tar.gz" APKINDEX \
            | awk -F: '$1 == "P" { p = substr($0, 3) } $1 == "V" { print p, substr($0, 3) }' >> "$INDEX_DIR/$arch"
    done
    echo "Index for $arch: $(wc -l < "$INDEX_DIR/$arch") packages"
done
echo

# Version of package $1 on architecture $2 (empty if the architecture lacks it).
index_version() {
    awk -v p="$1" '$1 == p { print $2; exit }' "$INDEX_DIR/$2"
}

# --- 4. Initialize variables to track updates ---
UPDATED_PACKAGES=""
TOTAL_PACKAGES=0
UPDATED_COUNT=0

# --- 5. Check one package and update its pin ---
update_package_with_tracking() {
    pkg_with_version="$1"  # e.g., tar=1.35-r2
    TOTAL_PACKAGES=$((TOTAL_PACKAGES + 1))

    # A package without an exact pin (name~version, or a bare name) has nothing to rewrite.
    case "$pkg_with_version" in
        *=*) ;;
        *)  echo "Package '$pkg_with_version' has no exact pin. Skipping."
            echo
            return ;;
    esac
    pkg=${pkg_with_version%%=*}
    current_version=${pkg_with_version#*=}

    echo "Checking package '$pkg' (current version: $current_version)"
    new_version=""
    seen=""
    same=1
    first=1
    for arch in $APK_ARCHES; do
        v=$(index_version "$pkg" "$arch")
        seen="$seen $arch=${v:-missing}"
        if [ "$first" -eq 1 ]; then
            new_version="$v"
            first=0
        elif [ "$v" != "$new_version" ]; then
            same=0
        fi
    done

    if [ "$same" -ne 1 ] || [ -z "$new_version" ]; then
        echo "  No version of '$pkg' that every architecture has (${seen# }). Skipping."
        echo
        return
    fi

    if [ "$current_version" != "$new_version" ]; then
        echo "  Updating '$pkg' from $current_version to $new_version"
        sed -i "s/${pkg}=${current_version}/${pkg}=${new_version}/g" "$DOCKERFILE"
        UPDATED_COUNT=$((UPDATED_COUNT + 1))
        if [ -z "$UPDATED_PACKAGES" ]; then
            UPDATED_PACKAGES="- $pkg ($current_version → $new_version)"
        else
            UPDATED_PACKAGES="$UPDATED_PACKAGES
- $pkg ($current_version → $new_version)"
        fi
    else
        echo "  '$pkg' is up-to-date ($current_version)."
    fi
    echo
}

# --- 6. Loop Over All Packages and Update ---
IFS='
'
for package in $packages; do
    IFS=' '
    update_package_with_tracking "$package"
    IFS='
'
done
unset IFS

# --- 7. Output summary ---
echo "=== UPDATE SUMMARY ==="
echo "Total packages checked: $TOTAL_PACKAGES"
echo "Packages updated: $UPDATED_COUNT"

if [ $UPDATED_COUNT -gt 0 ]; then
    echo "Updated packages:"
    echo "$UPDATED_PACKAGES"
    echo "✅ SUCCESS: $UPDATED_COUNT package(s) were updated."
    UPDATE_EXIT_CODE=0
else
    echo "No packages were updated."
    echo "✅ All packages are up-to-date."
    UPDATE_EXIT_CODE=0
fi

# Set GitHub Actions environment variables and outputs (only if running in GitHub Actions)
if [ -n "${GITHUB_ENV:-}" ]; then
    {
        echo "TOTAL_PACKAGES=$TOTAL_PACKAGES"
        echo "UPDATED_COUNT=$UPDATED_COUNT"
        
        if [ $UPDATED_COUNT -gt 0 ]; then
            echo "PACKAGES_UPDATED<<EOF"
            echo "$UPDATED_PACKAGES"
            echo "EOF"
            echo "HAS_UPDATES=true"
        else
            echo "PACKAGES_UPDATED=No packages needed updates"
            echo "HAS_UPDATES=false"
        fi
    } >> "$GITHUB_ENV"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        echo "total_packages=$TOTAL_PACKAGES"
        echo "updated_count=$UPDATED_COUNT"
        
        if [ $UPDATED_COUNT -gt 0 ]; then
            echo "packages_updated<<EOF"
            echo "$UPDATED_PACKAGES"
            echo "EOF"
            echo "has_updates=true"
        else
            echo "packages_updated=No packages needed updates"
            echo "has_updates=false"
        fi
    } >> "$GITHUB_OUTPUT"
fi

# Exit with appropriate code
exit $UPDATE_EXIT_CODE

