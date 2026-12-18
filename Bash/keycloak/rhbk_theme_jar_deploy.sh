#!/usr/bin/env bash

## Variables ##
RHBK_USER="${RHBK_USER:-rhbk}"
RHBK_DIR="${RHBK_DIR:-/opt/rhbk}"
THEMES_DIR="${RHBK_DIR}/themes"
JAR_DIR="${RHBK_DIR}/providers"
BACKUP_DIR="${BACKUP_DIR:-$HOME/backup}"
BACKUP_THEMES_DIR="${BACKUP_DIR}/themes"
BACKUP_JAR_DIR="${BACKUP_DIR}/providers"

help () {
  cat << EOF
Usage: $(basename "$0") SUBCOMMANDS [OPTIONS] [TARGET-FILE]

Description:
  Automatically backup existing same name file or directory
  Import themes or jar and restart rhbk service

SubCommands:
  theme             Import themes into theme dir
  jar               Import jar into jar dir

Options:
  --no-restart      Skips rhbk service restart 
  --no-backup       Skips backup

Inputs:
  .tgz              Theme compressed files
  .jar              Provider jar files

EOF
}

process_args () {
  
  RESTART="true"
  BACKUP="true"
  for arg in "$@"; do
    if [ "$arg" = "--no-restart" ]; then
      RESTART="false"
    elif [ "$arg" = "--no-backup" ]; then
      BACKUP="false"
    else
      TARGET="$arg"
      TARGET_BASENAME="$(basename $TARGET)"
    fi
  done

  if [ -z "${TARGET}" ]; then
    echo "TARGET-FILE cannot be empty"
  else
    echo "Selected file is ${TARGET}"
  fi
  
  cat << EOF
The script will run with the following parameters:

RESTART     ->    "$RESTART"
BACKUP      ->    "$BACKUP"
TARGET      ->    "$TARGET"
RHBK_DIR    ->    "$RHBK_DIR"

EOF
  while true; do
    read -r -p "RUN THE SCRIPT WITH THE SELECTED PARAMETERS? [Y|n]: " continue
    
    [ -z "$continue" ] && continue="Y" || continue="$continue"

    if [ "$continue" = "y" ] || [ "$continue" = "Y" ]; then
      echo "Continuing"
      break
    elif [ "$continue" = "n" ] || [ "$continue" = "N" ]; then 
      echo "Stopping" 
      exit 1
    else
      echo "Invalid Input"
    fi
  done
}

backup() {
  MODE="$1"
  BACKUP_TARGET="$2"

  [ -f "${BACKUP_JAR_DIR}" ] || mkdir -p "${BACKUP_JAR_DIR}"
  [ -f "${BACKUP_THEMES_DIR}" ] || mkdir -p "${BACKUP_THEMES_DIR}"

  case "$MODE" in
    theme)
      BACKUP_LOCATION="${BACKUP_THEMES_DIR}"
      ;;
    jar)
      BACKUP_LOCATION="${BACKUP_JAR_DIR}"
      ;;
    *)
      echo "Invalid input"
      exit 1
      ;;
  esac
 
  echo "Backup running for $BACKUP_TARGET to $BACKUP_LOCATION"
  cp -r $BACKUP_TARGET $BACKUP_LOCATION
  echo "Backup is done"
}

restart_rhbk () {
  echo "Restarting rhbk"
  systemctl restart rhbk
}

theme () {
  process_args "$@"

  if [ "$BACKUP" = "true" ]; then
    ## Get backup file name ##
    BACKUP_FILE_NAME=$(cut -d "." -f1 <<< "${TARGET_BASENAME}")
    BACKUP_FILE_PATH="${THEMES_DIR}/${BACKUP_FILE_NAME}"
    backup theme "$BACKUP_FILE_PATH"
  else
    echo "BACKUP is disabled. Skipping"
  fi

  echo "Importing ${TARGET} to ${THEMES_DIR}"
  tar -C "${THEMES_DIR}" -xzvf "${TARGET}"
  chown -R ${RHBK_USER}:${RHBK_USER} ${THEMES_DIR}/$(cut -d "." -f1 <<< "${TARGET_BASENAME}")
  echo "Imported successfully"

  if [ "$RESTART" = "true" ]; then
    restart_rhbk
  else
    echo "RESTART is disabled. Skipping"
  fi
}

jar () {
  process_args "$@"

  ## Get backup file path ## 
  BACKUP_FILE_PATH="${THEMES_DIR}/${TARGET_BASENAME}"
  backup jar "$BACKUP_FILE_PATH"

  echo "Importing ${TARGET} to ${JAR_DIR}"
  cp ${TARGET} ${JAR_DIR}
  chown -R ${RHBK_USER}:${RHBK_USER} ${JAR_DIR}/${TARGET_BASENAME}
  echo "Imported successfully"

  if [ "$RESTART" = "true" ]; then
    restart_rhbk
  else
    echo "RESTART is disabled. Skipping"
  fi
}

main () {
  OPTION="$1"
  shift
  case "$OPTION" in
    help)
      help
      ;;
    theme)
      theme "$@"
      ;;
    jar)
      jar "$@"
      ;;
    *)
      echo "Invalid input please run [ $(basename $0) help ]"
      exit 1
  esac
  echo "The script has exited successfully"
  exit 0
}

main "$@"
