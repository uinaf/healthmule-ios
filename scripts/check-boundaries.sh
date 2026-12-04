#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

fail() {
  echo "error: $*" >&2
  exit 1
}

core_files=()
while IFS= read -r -d '' swift_file; do
  core_files+=("${swift_file}")
done < <(find Sources/HealthMuleCore -type f -name '*.swift' -print0)

[[ "${#core_files[@]}" -gt 0 ]] ||
  fail "No Swift files found under Sources/HealthMuleCore."

awk '
  FNR == 1 { in_block = 0 }
  {
    line = $0
    out = ""
    i = 1
    n = length(line)
    while (i <= n) {
      two = substr(line, i, 2)
      if (in_block) {
        if (two == "*/") {
          in_block = 0
          i += 2
        } else {
          i += 1
        }
      } else if (two == "/*") {
        in_block = 1
        i += 2
      } else if (two == "//") {
        break
      } else {
        out = out substr(line, i, 1)
        i += 1
      }
    }
    if (out ~ /^[[:space:]]*(@[A-Za-z_][A-Za-z0-9_]*[[:space:]]+)*((public|internal|package|fileprivate|private)[[:space:]]+)?import[[:space:]]+/) {
      rest = out
      sub(/^[[:space:]]*(@[A-Za-z_][A-Za-z0-9_]*[[:space:]]+)*((public|internal|package|fileprivate|private)[[:space:]]+)?import[[:space:]]+/, "", rest)
      sub(/^(typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+/, "", rest)
      sub(/[[:space:];.].*$/, "", rest)
      if (rest != "Foundation") {
        printf "error: %s:%d: HealthMuleCore may only import Foundation (found %s).\n", FILENAME, FNR, rest > "/dev/stderr"
        failed = 1
      }
    }
  }
  END { exit failed ? 1 : 0 }
' "${core_files[@]}"

entitlements_file="HealthMuleApp/Resources/HealthMule.entitlements"
[[ -f "${entitlements_file}" ]] ||
  fail "Entitlements file is missing: ${entitlements_file}."

awk '
  {
    rest = $0
    while (match(rest, /<key>[^<]*<\/key>/)) {
      key = substr(rest, RSTART + 5, RLENGTH - 11)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      count += 1
      if (key == "com.apple.developer.healthkit") {
        has_healthkit = 1
      } else if (key != "com.apple.developer.healthkit.background-delivery") {
        printf "error: %s:%d: disallowed entitlement key %s.\n", FILENAME, FNR, key > "/dev/stderr"
        failed = 1
      }
      rest = substr(rest, RSTART + RLENGTH)
    }
  }
  END {
    if (count == 0 || !has_healthkit) {
      printf "error: %s: missing com.apple.developer.healthkit entitlement.\n", FILENAME > "/dev/stderr"
      exit 1
    }
    exit failed ? 1 : 0
  }
' "${entitlements_file}"

app_files=()
while IFS= read -r -d '' swift_file; do
  app_files+=("${swift_file}")
done < <(find HealthMuleApp -type f -name '*.swift' -print0)

[[ "${#app_files[@]}" -gt 0 ]] ||
  fail "No Swift files found under HealthMuleApp."

awk '
  function check_file(name, text,    has_hk, pos, rest, rem, ch, depth, expr, i, len) {
    has_hk = (text ~ /import[[:space:]]+HealthKit/ || text ~ /HKHealthStore/)

    if (text ~ /HKHealthStore([[:space:]]*\([[:space:]]*\))?[[:space:]]*\.[[:space:]]*save[[:space:]]*\(/) {
      printf "error: %s: HealthKit write call HKHealthStore.save is forbidden.\n", name > "/dev/stderr"
      failed = 1
    }
    if (has_hk && text ~ /\.[[:space:]]*save[[:space:]]*\(/) {
      printf "error: %s: HealthKit write call .save( is forbidden.\n", name > "/dev/stderr"
      failed = 1
    }

    rest = text
    while (match(rest, /(^|[^A-Za-z0-9_])toShare[[:space:]]*:/)) {
      rem = substr(rest, RSTART + RLENGTH)
      depth = 0
      expr = ""
      len = length(rem)
      for (i = 1; i <= len; i++) {
        ch = substr(rem, i, 1)
        if (ch == "(" || ch == "[" || ch == "{" || ch == "<") {
          depth += 1
        } else if (ch == ")" || ch == "]" || ch == "}" || ch == ">") {
          if (depth == 0) {
            break
          }
          depth -= 1
        } else if (ch == "," && depth == 0) {
          break
        }
        expr = expr ch
      }
      gsub(/[[:space:]]+/, "", expr)
      if (expr !~ /^(Set<HKSampleType>\(\)|Set\(\)|\[\]|nil)$/) {
        printf "error: %s: non-empty HealthKit toShare argument (%s) is forbidden.\n", name, expr > "/dev/stderr"
        failed = 1
      }
      rest = substr(rem, i)
    }
  }

  FNR == 1 {
    if (prev_file != "") {
      check_file(prev_file, buf)
    }
    prev_file = FILENAME
    buf = ""
    in_block = 0
  }
  {
    line = $0
    out = ""
    i = 1
    n = length(line)
    while (i <= n) {
      two = substr(line, i, 2)
      if (in_block) {
        if (two == "*/") {
          in_block = 0
          i += 2
        } else {
          i += 1
        }
      } else if (two == "/*") {
        in_block = 1
        i += 2
      } else if (two == "//") {
        break
      } else {
        out = out substr(line, i, 1)
        i += 1
      }
    }
    buf = buf out "\n"
  }
  END {
    if (prev_file != "") {
      check_file(prev_file, buf)
    }
    exit failed ? 1 : 0
  }
' "${app_files[@]}"

printf 'HealthMuleCore imports and read-only HealthKit boundaries verified.\n'
