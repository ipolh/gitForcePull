#!/bin/bash

set -u

REMOTE_NAME="origin"
MAX_BEHIND_COMMITS=1
MAX_COMMIT_AGE_DAYS=3
MAX_CHANGED_FILES=10
CHECK_ONLY=0
SKIP_FETCH=0

die() {
  echo "Ошибка: $1" >&2
  exit 1
}

confirm_continue() {
  local answer

  echo
  read -r -p "Продолжить выполнение скрипта? [y/N]: " answer
  answer="${answer%$'\r'}"   # ← убираем \r для Windows-терминалов

  case "$answer" in
    y|Y|yes|YES|д|Д|да|ДА)
      return 0
      ;;
    *)
      echo "Работа скрипта прервана."
      exit 1
      ;;
  esac
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -check)
      CHECK_ONLY=1
      ;;
    -f)
      SKIP_FETCH=1
      ;;
    *)
      die "неизвестный параметр: $1. Поддерживается только -check и -f."
      ;;
  esac
  shift
done

# Убедимся, что мы находимся в git-репозитории.
if ! git rev-parse --git-dir > /dev/null 2>&1; then
  die "это не git-репозиторий."
fi

# Выгружаем актуальные изменения.
if [ "$SKIP_FETCH" -eq 0 ]; then
  git fetch --all || die "не удалось выполнить git fetch."
else
  echo "Пропускаем git fetch (-f)."
fi

# Получаем имя текущей ветки.
current_branch=$(git rev-parse --abbrev-ref HEAD)
if [ "$current_branch" = "HEAD" ]; then
  die "сейчас checkout в detached HEAD, не удалось определить ветку."
fi

remote_branch="$REMOTE_NAME/$current_branch"
if ! git rev-parse --verify "$remote_branch" > /dev/null 2>&1; then
  die "удаленная ветка $remote_branch не найдена."
fi

# Проверяем, что в локальной ветке нет коммитов, не выгруженных в удаленный репозиторий.
ahead_count=$(git rev-list --count "$remote_branch"..HEAD)
if [ "$ahead_count" -gt 0 ]; then
  die "в локальной ветке есть коммиты, которых нет в $remote_branch: $ahead_count. Сначала выгрузите или уберите их."
fi

# Получаем последний коммит в локальной и удаленной ветке.
local_commit=$(git rev-parse HEAD)
remote_commit=$(git rev-parse "$remote_branch")

warnings=()

# Проверяем количество коммитов, на которое локальная ветка отстает от удаленной.
behind_count=$(git rev-list --count HEAD.."$remote_branch")
if [ "$behind_count" -gt "$MAX_BEHIND_COMMITS" ]; then
  warnings+=("Боевой отстает больше чем на $MAX_BEHIND_COMMITS коммит: $behind_count.")
fi

# Проверяем дату самого раннего коммита, который есть в удаленной ветке, но отсутствует локально.
if [ "$behind_count" -gt 0 ]; then
  oldest_remote_commit=$(git rev-list --reverse HEAD.."$remote_branch" | head -n 1)
  oldest_remote_commit_date=$(git log -1 --format=%ct "$oldest_remote_commit")
  current_date=$(date +%s)
  max_age_seconds=$((MAX_COMMIT_AGE_DAYS * 24 * 60 * 60))

  if [ -n "$oldest_remote_commit_date" ] && [ $((current_date - oldest_remote_commit_date)) -gt "$max_age_seconds" ]; then
    oldest_remote_commit_human=$(git log -1 --format=%ci --date=iso-strict "$oldest_remote_commit")
    warnings+=("Самый ранний новый коммит в $remote_branch старше $MAX_COMMIT_AGE_DAYS дней: $oldest_remote_commit_human.")
  fi
fi

# Получаем список измененных файлов между локальным и удаленным коммитом.
mapfile -t changed_files < <(git diff --name-only "$local_commit" "$remote_commit")
changed_files_count=${#changed_files[@]}
rollback_files=()
delete_files=()
missing_files=()

for file in "${changed_files[@]}"; do
  if git cat-file -e "$local_commit:$file" 2> /dev/null; then
    rollback_files+=("$file")
  elif [ -e "$file" ] || [ -L "$file" ]; then
    delete_files+=("$file")
  else
    missing_files+=("$file")
  fi
done

rollback_files_count=${#rollback_files[@]}
delete_files_count=${#delete_files[@]}
missing_files_count=${#missing_files[@]}

if [ "$changed_files_count" -gt "$MAX_CHANGED_FILES" ]; then
  warnings+=("Количество различающихся файлов больше $MAX_CHANGED_FILES: $changed_files_count.")
fi

if [ "${#warnings[@]}" -gt 0 ]; then
  echo "Обнаружены предупреждения:"
  printf ' - %s\n' "${warnings[@]}"
  confirm_continue
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "Режим проверки: откат и git pull выполняться не будут."
  if [ "$rollback_files_count" -gt 0 ]; then
    echo "Файлы, которые скрипт собирается откатывать:"
    printf '%s\n' "${rollback_files[@]}"
  else
    echo "Нет файлов для отката."
  fi
  if [ "$delete_files_count" -gt 0 ]; then
    echo "Файлы, которые скрипт собирается удалить, потому что их нет в локальном коммите:"
    printf '%s\n' "${delete_files[@]}"
  fi
  if [ "$missing_files_count" -gt 0 ]; then
    echo "Файлы, которых нет в локальном коммите и сейчас нет на диске:"
    printf '%s\n' "${missing_files[@]}"
  fi
  exit 0
fi

# Если есть измененные файлы, откатываем их.
if [ "$rollback_files_count" -gt 0 ]; then
  echo "Откатываем изменения в следующих файлах:"
  printf '%s\n' "${rollback_files[@]}"
  git checkout "$local_commit" -- "${rollback_files[@]}" || die "не удалось откатить измененные файлы."
else
  echo "Нет файлов для отката."
fi

if [ "$delete_files_count" -gt 0 ]; then
  echo "Удаляем файлы, которых нет в локальном коммите:"
  printf '%s\n' "${delete_files[@]}"
  rm -f -- "${delete_files[@]}" || die "не удалось удалить файлы, которых нет в локальном коммите."
fi

if [ "$missing_files_count" -gt 0 ]; then
  echo "Файлы, которых нет в локальном коммите и сейчас нет на диске:"
  printf '%s\n' "${missing_files[@]}"
fi

# Выполняем git pull.
echo "Выполняем git pull..."
git pull "$REMOTE_NAME" "$current_branch"
