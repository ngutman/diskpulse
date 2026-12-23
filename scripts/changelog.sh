#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_CHANGELOG="$ROOT_DIR/CHANGELOG.md"
DEFAULT_PLIST="$ROOT_DIR/Resources/Info.plist"

usage() {
  cat <<'USAGE'
Usage: ./scripts/changelog.sh <command> [options]

Commands:
  draft [version] [options]   Draft a Keep-a-Changelog section from Conventional Commits
                              since the latest v* tag (prints Markdown to stdout).
  release <version> [options] Finalize a release section in CHANGELOG.md (from --notes-file,
                              an existing [Unreleased] section, or drafted commits) and bump
                              Resources/Info.plist version/build.
  read <version> [options]    Print the release notes body for <version> from CHANGELOG.md.
  check [options]             Validate CHANGELOG.md formatting, dates, and release readiness.

Common options:
  --changelog <path>          Path to CHANGELOG.md (default: ./CHANGELOG.md)
  --plist <path>              Path to Info.plist (default: ./Resources/Info.plist)
  --date <YYYY-MM-DD>         Release date override (default: today)
  --today <YYYY-MM-DD>        Reference "today" date for future-date validation
  --since <git-ref>           Base git ref for `draft`/`release` (default: latest v* tag)
  --notes-file <path>         Markdown file containing release section body for `release`
  --no-bump-plist             Skip updating Info.plist during `release`
  --version <X.Y.Z>           Target version for `check` (rejects [Unreleased], requires
                              topmost matching section)
  -h, --help                  Show this help
USAGE
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

normalize_version() {
  local raw="${1:-}"
  raw="${raw#v}"
  printf '%s' "$raw"
}

validate_semver() {
  local v="$1"
  if [[ ! "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    die "Invalid semantic version: '$v' (expected X.Y.Z or X.Y.Z-prerelease)."
  fi
}

validate_date() {
  local d="$1"
  if [[ ! "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    return 1
  fi
  local normalized=""
  normalized="$(date -j -f "%Y-%m-%d" "$d" "+%Y-%m-%d" 2>/dev/null || true)"
  [[ "$normalized" == "$d" ]]
}

# Capitalize first character of a string safely.
capitalize_first() {
  local s="$1"
  if [[ -z "$s" ]]; then
    printf ''
    return
  fi
  local first="${s:0:1}"
  local rest="${s:1}"
  local upper
  upper="$(printf '%s' "$first" | tr '[:lower:]' '[:upper:]')"
  printf '%s%s' "$upper" "$rest"
}

cmd_draft() {
  local version=""
  local since_ref=""
  local release_date
  release_date="$(date +%Y-%m-%d)"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --since)
        since_ref="${2:-}"
        shift 2
        ;;
      --date)
        release_date="${2:-}"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        die "Unknown option for draft: $1"
        ;;
      *)
        if [[ -z "$version" ]]; then
          version="$(normalize_version "$1")"
          shift
        else
          die "Unexpected argument for draft: $1"
        fi
        ;;
    esac
  done

  if [[ -n "$version" ]]; then
    validate_semver "$version"
  fi
  validate_date "$release_date" || die "Invalid date: '$release_date' (expected YYYY-MM-DD)."

  if [[ -z "$since_ref" ]]; then
    since_ref="$(git -C "$ROOT_DIR" describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
  fi

  local range="HEAD"
  if [[ -n "$since_ref" ]]; then
    range="${since_ref}..HEAD"
  fi

  local added=()
  local changed=()
  local fixed=()
  local security=()
  local skipped=()

  while IFS= read -r subject || [[ -n "$subject" ]]; do
    [[ -z "$subject" ]] && continue

    # Skip release-prep commits from drafted notes
    local skip_re='^(Prepare v|build\(release\):|chore\(release\):)'
    if [[ "$subject" =~ $skip_re ]]; then
      skipped+=("$subject")
      continue
    fi

    local cc_re='^([a-zA-Z]+)(\([^)]+\))?(!)?: (.+)$'
    if [[ "$subject" =~ $cc_re ]]; then
      local ctype="${BASH_REMATCH[1]}"
      local scope="${BASH_REMATCH[2]}"
      local desc="${BASH_REMATCH[4]}"
      local ctype_lower
      ctype_lower="$(printf '%s' "$ctype" | tr '[:upper:]' '[:lower:]')"

      local bullet
      bullet="$(capitalize_first "$desc")"
      if [[ -n "$scope" ]]; then
        local clean_scope="${scope#(}"
        clean_scope="${clean_scope%)}"
        bullet="**${clean_scope}:** ${bullet}"
      fi

      case "$ctype_lower" in
        feat)
          added+=("- $bullet")
          ;;
        fix)
          fixed+=("- $bullet")
          ;;
        sec|security)
          security+=("- $bullet")
          ;;
        perf|refactor|build|revert)
          changed+=("- $bullet")
          ;;
        docs|test|tests|ci|chore|style)
          skipped+=("$subject")
          ;;
        *)
          changed+=("- $bullet")
          ;;
      esac
    else
      changed+=("- $(capitalize_first "$subject")")
    fi
  done < <(git -C "$ROOT_DIR" log --no-merges --pretty=format:%s "$range")

  if [[ -n "$version" ]]; then
    echo "## [$version] — $release_date"
  else
    echo "## [Unreleased]"
  fi

  local has_any=0
  if (( ${#added[@]} > 0 )); then
    has_any=1
    echo ""
    echo "### Added"
    printf '%s\n' "${added[@]}"
  fi
  if (( ${#changed[@]} > 0 )); then
    has_any=1
    echo ""
    echo "### Changed"
    printf '%s\n' "${changed[@]}"
  fi
  if (( ${#fixed[@]} > 0 )); then
    has_any=1
    echo ""
    echo "### Fixed"
    printf '%s\n' "${fixed[@]}"
  fi
  if (( ${#security[@]} > 0 )); then
    has_any=1
    echo ""
    echo "### Security"
    printf '%s\n' "${security[@]}"
  fi

  if (( has_any == 0 )); then
    echo ""
    echo "### Changed"
    echo "- Maintenance release."
  fi

  if (( ${#skipped[@]} > 0 )); then
    {
      echo ""
      echo "# Skipped internal commits in $range (${#skipped[@]}):"
      for s in "${skipped[@]}"; do
        echo "#   - $s"
      done
    } >&2
  fi
}

cmd_read() {
  local version=""
  local changelog="$DEFAULT_CHANGELOG"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --changelog)
        changelog="${2:-}"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        die "Unknown option for read: $1"
        ;;
      *)
        if [[ -z "$version" ]]; then
          version="$(normalize_version "$1")"
          shift
        else
          die "Unexpected argument for read: $1"
        fi
        ;;
    esac
  done

  [[ -n "$version" ]] || die "Usage: ./scripts/changelog.sh read <version> [--changelog <path>]"
  validate_semver "$version"
  [[ -f "$changelog" ]] || die "Changelog not found: $changelog"

  local body
  body="$(awk -v ver="$version" '
    BEGIN { in_sec = 0; found = 0 }
    /^## \[/ {
      if (in_sec) { exit }
      prefix = "## [" ver "]"
      if (index($0, prefix) == 1) {
        rest = substr($0, length(prefix) + 1)
        if (rest == "" || rest ~ /^[[:space:]]+/) {
          in_sec = 1
          found = 1
          next
        }
      }
    }
    in_sec { print }
    END {
      if (!found) { exit 2 }
    }
  ' "$changelog")" || {
    local rc=$?
    if (( rc == 2 )); then
      die "Version '$version' not found in $changelog."
    fi
    exit "$rc"
  }

  # Trim leading and trailing blank lines
  body="$(printf '%s\n' "$body" | awk '
    { lines[NR] = $0 }
    END {
      start = 1
      while (start <= NR && lines[start] ~ /^[[:space:]]*$/) start++
      end = NR
      while (end >= start && lines[end] ~ /^[[:space:]]*$/) end--
      for (i = start; i <= end; i++) print lines[i]
    }
  ')"

  if [[ -z "$body" ]]; then
    die "Section for version '$version' in $changelog is empty."
  fi

  printf '%s\n' "$body"
}

cmd_check() {
  local changelog="$DEFAULT_CHANGELOG"
  local target_version=""
  local today
  today="$(date +%Y-%m-%d)"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --changelog)
        changelog="${2:-}"
        shift 2
        ;;
      --version)
        target_version="$(normalize_version "${2:-}")"
        shift 2
        ;;
      --today)
        today="${2:-}"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option for check: $1"
        ;;
    esac
  done

  [[ -f "$changelog" ]] || die "Changelog not found: $changelog"
  validate_date "$today" || die "Invalid --today date: '$today' (expected YYYY-MM-DD)."
  if [[ -n "$target_version" ]]; then
    validate_semver "$target_version"
  fi

  local first_line=""
  first_line="$(head -n 1 "$changelog")"
  if [[ "$first_line" != "# Changelog" ]]; then
    die "$changelog must start with '# Changelog' (found: '$first_line')."
  fi

  local headings=()
  local seen_versions=" "
  local first_version=""
  local has_unreleased=0
  local current_heading=""
  local current_has_body=0
  local line_no=0

  while IFS= read -r line || [[ -n "$line" ]]; do
    line_no=$((line_no + 1))
    if [[ "$line" == "## "* ]]; then
      # Finalize previous section
      if [[ -n "$current_heading" && "$current_has_body" == "0" ]]; then
        die "Empty changelog section: '$current_heading' in $changelog."
      fi
      current_heading="$line"
      current_has_body=0
      headings+=("$line")

      local release_re='^## \[([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)\] (—|-) ([0-9]{4}-[0-9]{2}-[0-9]{2})$'
      if [[ "$line" == "## [Unreleased]" ]]; then
        has_unreleased=1
        if [[ "$seen_versions" == *" Unreleased "* ]]; then
          die "Duplicate '## [Unreleased]' section at line $line_no in $changelog."
        fi
        seen_versions="${seen_versions}Unreleased "
      elif [[ "$line" =~ $release_re ]]; then
        local ver="${BASH_REMATCH[1]}"
        local dt="${BASH_REMATCH[4]}"
        if ! validate_date "$dt"; then
          die "Invalid release date '$dt' at line $line_no in $changelog."
        fi
        if [[ "$dt" > "$today" ]]; then
          die "Release date '$dt' for version $ver is in the future (today: $today)."
        fi
        if [[ "$seen_versions" == *" $ver "* ]]; then
          die "Duplicate version heading '[$ver]' at line $line_no in $changelog."
        fi
        seen_versions="${seen_versions}${ver} "
        if [[ -z "$first_version" ]]; then
          first_version="$ver"
        fi
      else
        die "Malformed release heading at line $line_no in $changelog: '$line' (expected '## [X.Y.Z] — YYYY-MM-DD' or '## [Unreleased]')."
      fi
    elif [[ -n "$current_heading" ]]; then
      if [[ "$line" =~ [^[:space:]] ]]; then
        current_has_body=1
      fi
    fi
  done < "$changelog"

  if (( ${#headings[@]} == 0 )); then
    die "$changelog has no release sections."
  fi
  if [[ -n "$current_heading" && "$current_has_body" == "0" ]]; then
    die "Empty changelog section: '$current_heading' in $changelog."
  fi

  if [[ -n "$target_version" ]]; then
    if (( has_unreleased == 1 )); then
      die "$changelog still contains an '## [Unreleased]' section. Finalize it for $target_version before releasing."
    fi
    if [[ "$seen_versions" != *" $target_version "* ]]; then
      die "$changelog does not contain a finalized '## [$target_version] — YYYY-MM-DD' section."
    fi
    if [[ "$first_version" != "$target_version" ]]; then
      die "Topmost release in $changelog is '$first_version', expected '$target_version'."
    fi
  fi
}

cmd_release() {
  local version=""
  local changelog="$DEFAULT_CHANGELOG"
  local plist="$DEFAULT_PLIST"
  local notes_file=""
  local since_ref=""
  local bump_plist=1
  local release_date
  release_date="$(date +%Y-%m-%d)"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --changelog)
        changelog="${2:-}"
        shift 2
        ;;
      --plist)
        plist="${2:-}"
        shift 2
        ;;
      --notes-file)
        notes_file="${2:-}"
        shift 2
        ;;
      --since)
        since_ref="${2:-}"
        shift 2
        ;;
      --date)
        release_date="${2:-}"
        shift 2
        ;;
      --no-bump-plist)
        bump_plist=0
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        die "Unknown option for release: $1"
        ;;
      *)
        if [[ -z "$version" ]]; then
          version="$(normalize_version "$1")"
          shift
        else
          die "Unexpected argument for release: $1"
        fi
        ;;
    esac
  done

  [[ -n "$version" ]] || die "Usage: ./scripts/changelog.sh release <version> [options]"
  validate_semver "$version"
  validate_date "$release_date" || die "Invalid date: '$release_date' (expected YYYY-MM-DD)."
  [[ -f "$changelog" ]] || die "Changelog not found: $changelog"

  if grep -q -F "## [$version]" "$changelog"; then
    die "$changelog already contains a section for version $version."
  fi

  local tmp_file
  local block_file
  tmp_file="$(mktemp)"
  block_file="$(mktemp)"
  trap 'rm -f "${tmp_file:-}" "${block_file:-}"' RETURN

  if [[ -n "$notes_file" ]]; then
    [[ -f "$notes_file" ]] || die "Notes file not found: $notes_file"
    local notes_content
    notes_content="$(cat "$notes_file")"
    [[ -n "$(printf '%s' "$notes_content" | tr -d '[:space:]')" ]] || die "Notes file is empty: $notes_file"

    if grep -q -F "## [Unreleased]" "$changelog"; then
      die "$changelog contains '## [Unreleased]'. Remove or promote it instead of passing --notes-file."
    fi

    if [[ "$(head -n 1 "$notes_file")" == "## ["* ]]; then
      cat "$notes_file" > "$block_file"
    else
      {
        printf '## [%s] — %s\n\n' "$version" "$release_date"
        cat "$notes_file"
      } > "$block_file"
    fi

    awk -v bfile="$block_file" '
      BEGIN { inserted = 0 }
      !inserted && /^## \[/ {
        while ((getline bline < bfile) > 0) print bline
        close(bfile)
        print ""
        inserted = 1
      }
      { print }
      END {
        if (!inserted) {
          print ""
          while ((getline bline < bfile) > 0) print bline
          close(bfile)
        }
      }
    ' "$changelog" > "$tmp_file"
  elif grep -q -x "## \[Unreleased\]" "$changelog"; then
    # Promote existing [Unreleased] section in place
    awk -v ver="$version" -v dt="$release_date" '
      $0 == "## [Unreleased]" && !replaced {
        print "## [" ver "] — " dt
        replaced = 1
        next
      }
      { print }
    ' "$changelog" > "$tmp_file"
  else
    # Draft from commits since latest tag and prepend before first ## [ heading
    local draft_args=("$version" "--date" "$release_date")
    if [[ -n "$since_ref" ]]; then
      draft_args+=("--since" "$since_ref")
    fi
    cmd_draft "${draft_args[@]}" > "$block_file"

    awk -v bfile="$block_file" '
      BEGIN { inserted = 0 }
      !inserted && /^## \[/ {
        while ((getline bline < bfile) > 0) print bline
        close(bfile)
        print ""
        inserted = 1
      }
      { print }
      END {
        if (!inserted) {
          print ""
          while ((getline bline < bfile) > 0) print bline
          close(bfile)
        }
      }
    ' "$changelog" > "$tmp_file"
  fi

  # Validate resulting changelog strictly before replacing target file atomically
  cmd_check --changelog "$tmp_file" --version "$version" --today "$release_date"

  mv "$tmp_file" "$changelog"
  rm -f "$block_file"
  trap - RETURN

  if (( bump_plist == 1 )); then
    [[ -f "$plist" ]] || die "Info.plist not found: $plist"
    local current_build
    current_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null || echo "0")"
    if [[ ! "$current_build" =~ ^[0-9]+$ ]]; then
      die "CFBundleVersion in $plist is not an integer: '$current_build'."
    fi
    local next_build=$((current_build + 1))
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $next_build" "$plist"
    echo "==> Updated $changelog and bumped $plist to $version (build $next_build)."
  else
    echo "==> Updated $changelog for $version (--no-bump-plist)."
  fi
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    draft)
      shift
      cmd_draft "$@"
      ;;
    release)
      shift
      cmd_release "$@"
      ;;
    read|notes)
      shift
      cmd_read "$@"
      ;;
    check)
      shift
      cmd_check "$@"
      ;;
    -h|--help|"")
      usage
      [[ -n "$cmd" ]] && exit 0 || exit 64
      ;;
    *)
      die "Unknown command: '$cmd' (run './scripts/changelog.sh --help')."
      ;;
  esac
}

main "$@"
