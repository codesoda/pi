#!/bin/bash
set -eu
repo=$(cd "$(dirname "$0")" && pwd -P)
base=${HOME:?}/.pi/agent
mkdir -p "$base/skills"
backup=''
names='prompts agents models.json skills/pr-watch'

is_linked() {
  [ -L "$base/$1" ] && [ "$(readlink "$base/$1")" = "$repo/$1" ]
}

# True if linking cannot lose this file's content: it matches the checkout, or
# a version of the same path in origin/main's history (as of the last fetch).
is_saved() {
  local file=$1 path=$2 hash
  [ -f "$file" ] || return 1
  if cmp -s "$file" "$repo/$path"; then return 0; fi
  hash=$(git -C "$repo" hash-object --path="$path" --stdin < "$file") || return 1
  [ -n "$hash" ] || return 1
  git -C "$repo" --literal-pathspecs log -m --full-history --format= --raw --no-abbrev \
    origin/main -- "$path" 2>/dev/null | grep -F "$hash" >/dev/null
}

# Print each path under an existing destination that has unpushed content.
list_unpushed() {
  local name=$1 target=$base/$1 file path
  if [ -d "$target" ] && [ -d "$repo/$name" ]; then
    find "$target/" ! -type d ! -name .DS_Store -print0 |
      while IFS= read -r -d '' file; do
        path=${file#"$target/"}
        path=$name/${path#/} # BSD find prints "dir//file"
        is_saved "$file" "$path" || echo "$path"
      done
  elif [ -L "$target" ] && [ ! -e "$target" ]; then
    echo "$name (broken symlink)"
  else
    is_saved "$target" "$name" || echo "$name"
  fi
}

blocked=''
for name in $names; do
  target=$base/$name
  if is_linked "$name"; then continue; fi
  if [ ! -e "$repo/$name" ] || [ "$target" -ef "$repo/$name" ]; then
    echo "Check source and destination for $name" >&2
    exit 1
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    unpushed=$(list_unpushed "$name")
    if [ -z "$unpushed" ]; then
      echo "$target has no unpushed changes"
    elif [ "${1:-}" != --backup ]; then
      blocked=1
      echo "$target has changes that are not in origin/main:" >&2
      printf '%s\n' "$unpushed" | sed 's/^/  /' >&2
      echo "  Compare: diff -ru \"$target\" \"$repo/$name\"" >&2
    fi
  fi
done
if [ -n "$blocked" ]; then
  echo "Nothing was linked. Save the changes you want to keep, then use --backup to move existing paths aside." >&2
  exit 1
fi

for name in $names; do
  target=$base/$name
  if is_linked "$name"; then continue; fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    if [ -z "$backup" ]; then
      backup=$(mktemp -d "$HOME/.pi/pre-sync.XXXXXXXX")
      echo "Backup: $backup"
    fi
    mkdir -p "$(dirname "$backup/$name")"
    mv "$target" "$backup/$name"
  fi
  ln -s "$repo/$name" "$target"
  echo "Linked $target -> $repo/$name"
done
