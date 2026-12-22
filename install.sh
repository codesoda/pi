#!/bin/bash
set -eu
repo=$(cd "$(dirname "$0")" && pwd -P)
base=${HOME:?}/.pi/agent
mkdir -p "$base"
backup=''
names='prompts agents models.json'
for name in $names; do
  target=$base/$name
  if [ -L "$target" ] && [ "$(readlink "$target")" = "$repo/$name" ]; then continue; fi
  if [ ! -e "$repo/$name" ] || [ "$target" -ef "$repo/$name" ]; then
    echo "Check source and destination for $name" >&2
    exit 1
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    if [ "${1:-}" != --backup ]; then
      echo "$target already exists. Compare it with $repo/$name, then use --backup to move existing paths aside." >&2
      exit 1
    fi
  fi
done
for name in $names; do
  target=$base/$name
  if [ -L "$target" ] && [ "$(readlink "$target")" = "$repo/$name" ]; then continue; fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    if [ -z "$backup" ]; then
      backup=$(mktemp -d "$HOME/.pi/pre-sync.XXXXXXXX")
      echo "Backup: $backup"
    fi
    mv "$target" "$backup/$name"
  fi
  ln -s "$repo/$name" "$target"
  echo "Linked $target -> $repo/$name"
done
