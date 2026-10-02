#!/usr/bin/env bash
set -u

API_ROOT="${PUSH_TO_GITHUB_API_URL:-https://api.github.com}"
API_VERSION="2022-11-28"
WORK_DIR=""
TOKEN=""
OWNER=""
REPO=""
BRANCH=""
BRANCH_KIND="existing"
MODE="keep"
SOURCE=""
SOURCE_LABEL=""
FILE_TOTAL=0
API_STATUS=""
API_BODY=""
PARENT_SHA=""
BASE_TREE_SHA=""
ENTRY_COUNT=0
FILE_LIST=""
TARGET_SUBDIR=""
UPLOAD_MODE="auto"

# ----------------------------------------------------------------------------
# BNDR LLC — push-to-github-simple.sh
# Questions / comments / concerns: bndr.labs@gmail.com
# ----------------------------------------------------------------------------

say() { printf '%s\n' "$*"; }
stop() { say ""; say "$1"; exit 1; }
cleanup() {
  TOKEN=""
  if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then rm -rf -- "$WORK_DIR"; fi
}
trap cleanup EXIT HUP INT TERM

trim() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

clean_dropped_path() {
  local v out ch escaped i
  v="$(trim "$1")"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\") v="${v#\'}"; v="${v%\'}" ;;
  esac
  case "$v" in
    [A-Za-z]:\\*) v="${v//\\//}" ;;
    *)
      out=""; escaped=0; i=0
      while [ "$i" -lt "${#v}" ]; do
        ch="${v:$i:1}"
        if [ "$escaped" -eq 1 ]; then out="${out}${ch}"; escaped=0
        elif [ "$ch" = "\\" ]; then escaped=1
        else out="${out}${ch}"
        fi
        i=$((i + 1))
      done
      [ "$escaped" -eq 0 ] || out="${out}\\"
      v="$out"
      ;;
  esac
  printf '%s' "$v"
}

json_escape() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  v="${v//$'\n'/\\n}"
  v="${v//$'\r'/\\r}"
  v="${v//$'\t'/\\t}"
  printf '%s' "$v"
}

first_sha() {
  LC_ALL=C grep -Eo '"sha"[[:space:]]*:[[:space:]]*"[0-9a-f]{40}"' "$1" | head -1 | grep -Eo '[0-9a-f]{40}'
}

tree_sha_from_commit() {
  LC_ALL=C grep -Eo '"tree"[[:space:]]*:[[:space:]]*\{[^}]*\}' "$1" | head -1 | \
    grep -Eo '"sha"[[:space:]]*:[[:space:]]*"[0-9a-f]{40}"' | head -1 | grep -Eo '[0-9a-f]{40}'
}

github_message() {
  local msg
  msg="$(sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -1)"
  [ -n "$msg" ] && printf '%s' "$msg" || printf '%s' "GitHub did not explain the problem."
}

api_call() {
  local method="$1" endpoint="$2" data_file="${3:-}" result curl_config
  API_BODY="$WORK_DIR/answer.json"

  # Feed authentication/config to curl over stdin so the token is never
  # written to a temporary credentials file by this script.
  curl_config="$(printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: %s"\nheader = "User-Agent: Simple-GitHub-Uploader"\n' "$TOKEN" "$API_VERSION")"

  if [ -n "$data_file" ]; then
    result="$(printf '%s\n' "$curl_config" | curl --disable --config - --silent --show-error --location \
      --connect-timeout 20 --max-time 900 --request "$method" --output "$API_BODY" \
      --write-out '%{http_code}' --data-binary "@$data_file" --url "$API_ROOT$endpoint")" || {
        API_STATUS="000"; return 1;
      }
  else
    result="$(printf '%s\n' "$curl_config" | curl --disable --config - --silent --show-error --location \
      --connect-timeout 20 --max-time 900 --request "$method" --output "$API_BODY" \
      --write-out '%{http_code}' --url "$API_ROOT$endpoint")" || {
        API_STATUS="000"; return 1;
      }
  fi
  API_STATUS="$result"
  return 0
}

valid_owner_or_repo() {
  case "$1" in ""|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

valid_branch_name() {
  local v="$1"
  [ -n "$v" ] || return 1
  case "$v" in
    /*|*/|.*|*/.*|*.|*..*|*//*|*.lock|*.lock/*|*'@{'*|*' '*|*~*|*^*|*:*|*\?*|*\**|*\[*|*\\*) return 1 ;;
  esac
  case "$v" in *[!A-Za-z0-9._/-]*) return 1 ;; esac
  return 0
}

get_branch_state() {
  local b="$1"
  api_call GET "/repos/$OWNER/$REPO/git/ref/heads/$b" || return 1
  [ "$API_STATUS" = "200" ] || return 1
  PARENT_SHA="$(first_sha "$API_BODY")"
  [ -n "$PARENT_SHA" ] || return 1
  api_call GET "/repos/$OWNER/$REPO/git/commits/$PARENT_SHA" || return 1
  [ "$API_STATUS" = "200" ] || return 1
  BASE_TREE_SHA="$(tree_sha_from_commit "$API_BODY")"
  [ -n "$BASE_TREE_SHA" ] || return 1
  return 0
}

append_tree_entry() {
  local path="$1" mode="$2" sha="$3" escaped
  escaped="$(json_escape "$path")"
  [ "$ENTRY_COUNT" -eq 0 ] || printf ',' >> "$WORK_DIR/entries.json"
  printf '{"path":"%s","mode":"%s","type":"blob","sha":"%s"}' "$escaped" "$mode" "$sha" >> "$WORK_DIR/entries.json"
  ENTRY_COUNT=$((ENTRY_COUNT + 1))
}

print_header() {
  say "================================================================"
  say "                 ____  _   _ ____  ____    _     _     ____"
  say "                | __ )| \ | |  _ \|  _ \  | |   | |   / ___|"
  say "                |  _ \|  \| | | | | |_) | | |   | |  | |"
  say "                | |_) | |\  | |_| |  _ <  | |___| |__| |___"
  say "                |____/|_| \_|____/|_| \_\ |_____|_____\____|"
  say "                          B N D R   L L C"
  say "================================================================"
  say " Questions / comments / concerns: bndr.labs@gmail.com"
  say "----------------------------------------------------------------"
  say " This tool uploads a folder (or .zip) to GitHub using a token."
  say " No project files are uploaded until the final confirmation step."
  say "================================================================"
  say ""
}

print_token_help() {
  say "----------------------------------------------------------------"
  say " HOW TO GET A GITHUB TOKEN (done in your browser, live on GitHub)"
  say "----------------------------------------------------------------"
  say " Step 1: Open https://github.com/settings/tokens"
  say "         (Click your avatar top-right -> Settings -> scroll down"
  say "          the left menu -> Developer settings -> Personal access"
  say "          tokens -> Tokens (classic))."
  say ""
  say " Step 2: Click the button labeled 'Generate new token' and choose"
  say "         'Generate new token (classic)' from the dropdown."
  say ""
  say " Step 3: Fill in the form:"
  say "   - Note:        anything you like, e.g. 'simple-uploader'"
  say "   - Expiration:  pick a date (90 days is a safe default)"
  say "   - Scopes:      TICK the box next to 'repo' (full control of"
  say "                 private repositories). That single tick covers"
  say "                 everything this tool needs."
  say ""
  say " Step 4: Scroll to the very bottom and click the green button"
  say "         'Generate token'."
  say ""
  say " Step 5: COPY the long string shown at the top of the next page."
  say "         It starts with 'ghp_' or 'github_pat_'. You will only"
  say "         see it ONCE - if you lose it, regenerate."
  say ""
  say " Step 6: Paste it below when prompted. It is sent ONLY to GitHub"
  say "         and is never written to disk."
  say "----------------------------------------------------------------"
  say ""
}

retry_or_cancel() {
  # Returns 0 = RETRY, 1 = CANCEL. Invalid input is re-prompted.
  local prompt="$1" ans
  while :; do
    say ""
    say "$prompt"
    say "  R) Try again"
    say "  C) Cancel and exit"
    printf 'Choose R or C: '
    IFS= read -r ans
    case "$(printf '%s' "$ans" | tr '[:lower:]' '[:upper:]')" in
      R) return 0 ;;
      C) return 1 ;;
      *) say "Please choose R or C." ;;
    esac
  done
}

command -v curl >/dev/null 2>&1 || stop "This computer is missing curl."
command -v base64 >/dev/null 2>&1 || stop "This computer is missing base64."
command -v find >/dev/null 2>&1 || stop "This computer is missing find."
command -v readlink >/dev/null 2>&1 || stop "This computer is missing readlink."

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/push-to-github-simple.XXXXXX")" || stop "Could not create a temporary folder."
chmod 700 "$WORK_DIR"

# ============================================================================
# MAIN FLOW (with retry loops where it makes sense)
# ============================================================================

print_header

# ----------------------------------------------------------------------------
# STEP 1 — FILES (folder OR .zip)
# ----------------------------------------------------------------------------
gather_files() {
  local attempt_src raw_source top_count subdir_choice subdir_name \
        file_total_attempt current_file bytes link_target
  while :; do
    say "STEP 1 - FILES TO UPLOAD"
    say "Drag a FOLDER or a .zip file here, then press Enter."
    say "  - Folder example:  /Users/you/projects/my-site"
    say "  - ZIP example:     /Users/you/Downloads/site-backup.zip"
    printf '> '
    IFS= read -r raw_source
    SOURCE="$(clean_dropped_path "$raw_source")"

    if [ -z "$SOURCE" ]; then
      say "That was blank. Try again, or press Ctrl+C to quit."
      continue
    fi

    if [ ! -e "$SOURCE" ]; then
      say "I could not find anything at: $SOURCE"
      say "Check the path and try again. Tip: drag the file/folder"
      say "straight into this window - the path will be typed for you."
      continue
    fi

    # --- ZIP handling (robust, auto) ---
    if [ -f "$SOURCE" ]; then
      case "$SOURCE" in
        *.zip|*.ZIP|*.Zip|*.ZIPX|*.zipx)
          command -v unzip >/dev/null 2>&1 || {
            say "This computer does not have 'unzip' installed."
            say "On macOS it is built in. On Linux run:  sudo apt install unzip"
            say "On Windows use Git Bash or WSL. Then try again."
            continue
          }
          # Test integrity first
          if ! unzip -tq "$SOURCE" >/dev/null 2>&1; then
            say "That .zip looks broken or is not a real ZIP archive."
            say "Re-download or re-export it, then try again."
            continue
          fi
          rm -rf -- "$WORK_DIR/unpacked"
          mkdir -p "$WORK_DIR/unpacked"
          if ! unzip -q "$SOURCE" -d "$WORK_DIR/unpacked" >/dev/null 2>&1; then
            say "The .zip could not be unpacked (it may use a format"
            say "unzip does not support, like 7z or RAR)."
            say "Re-save it as a standard .zip and try again."
            continue
          fi
          # Strip macOS junk
          rm -rf -- "$WORK_DIR/unpacked/__MACOSX" 2>/dev/null || true
          find "$WORK_DIR/unpacked" -name '.DS_Store' -delete 2>/dev/null || true

          shopt -s dotglob nullglob
          TOP=("$WORK_DIR/unpacked"/*)
          top_count="${#TOP[@]}"
          shopt -u dotglob nullglob

          if [ "$top_count" -eq 1 ] && [ -d "${TOP[0]}" ]; then
            SOURCE="${TOP[0]}"
            say "(Unzipped into a single folder: $(basename "$SOURCE"))"
          elif [ "$top_count" -ge 1 ]; then
            SOURCE="$WORK_DIR/unpacked"
            say "(Unzipped $top_count top-level items into one folder)"
          else
            say "The .zip appears to be empty."
            continue
          fi
          ;;
        *)
          say "That is a file, but not a .zip. Drop either a FOLDER"
          say "or a .zip file."
          continue
          ;;
      esac
    elif [ ! -d "$SOURCE" ]; then
      say "That path is neither a folder nor a .zip."
      continue
    fi

    # If we made it here, SOURCE is a directory.
    SOURCE_LABEL="$(basename "$SOURCE")"
    break
  done

  # Build the file list (existing exclusions kept intact)
  FILE_LIST="$WORK_DIR/files.list"
  find "$SOURCE" \
    \( -type d \( -name .git -o -name __MACOSX -o -name node_modules -o -name .next -o -name dist -o -name build -o -name coverage -o -name .turbo -o -name .cache -o -name .parcel-cache -o -name .vercel -o -name .netlify \) -prune \) -o \
    \( -type f -o -type l \) \
    ! -name .DS_Store ! -name Thumbs.db ! -name desktop.ini \
    ! -name '.env' ! -name '.env.local' ! -name '.env.*.local' \
    -print0 > "$FILE_LIST"

  FILE_TOTAL=0
  while IFS= read -r -d '' current_file; do
    FILE_TOTAL=$((FILE_TOTAL + 1))
    if [ -L "$current_file" ]; then link_target="$(readlink "$current_file")"; bytes="${#link_target}"; else bytes="$(wc -c < "$current_file" | tr -d '[:space:]')"; fi
    [ "$bytes" -le 104857600 ] || stop "One file is too large for GitHub (100 MB max): $(basename "$current_file")"
  done < "$FILE_LIST"
  [ "$FILE_TOTAL" -gt 0 ] || stop "That folder has no files to upload."

  say "Found $FILE_TOTAL file(s) to upload."
}

# ----------------------------------------------------------------------------
# STEP 2 — GITHUB NAME (with retry)
# ----------------------------------------------------------------------------
gather_owner() {
  local raw_owner
  while :; do
    say ""
    say "STEP 2 - YOUR GITHUB NAME"
    say "This is the name shown at the top of YOUR GitHub profile."
    say "Example: for github.com/octocat  ->  octocat"
    printf 'GitHub name: '
    IFS= read -r raw_owner
    OWNER="$(trim "$raw_owner")"
    if valid_owner_or_repo "$OWNER"; then
      return 0
    fi
    say "That name contains characters GitHub does not allow."
    say "Use only letters, numbers, dots, dashes, underscores."
  done
}

# ----------------------------------------------------------------------------
# STEP 3 — REPOSITORY (with retry)
# ----------------------------------------------------------------------------
gather_repo() {
  local raw_repo
  while :; do
    say ""
    say "STEP 3 - REPOSITORY NAME"
    say "Open the repository on GitHub. Its name is the LAST word"
    say "in the page address."
    say "Example: github.com/octocat/hello-world  ->  hello-world"
    printf 'Repository name: '
    IFS= read -r raw_repo
    REPO="$(trim "$raw_repo")"
    if valid_owner_or_repo "$REPO"; then
      return 0
    fi
    say "That repository name contains characters GitHub does not allow."
    say "Use only letters, numbers, dots, dashes, underscores."
  done
}

# ----------------------------------------------------------------------------
# STEP 4 — BRANCH (with retry)
# ----------------------------------------------------------------------------
gather_branch() {
  local raw_branch raw_existing_branch raw_new_branch choice_upper
  while :; do
    say ""
    say "STEP 4 - BRANCH"
    say "Where should the files go?"
    say "  1) Use the 'main' branch                 (press 1 or Enter)"
    say "  2) Use an EXISTING branch you name       (press 2)"
    say "  3) Create a BRAND-NEW clean branch (history parent: main) (3 or NEW)"
    printf '> '
    IFS= read -r raw_branch
    raw_branch="$(trim "$raw_branch")"
    choice_upper="$(printf '%s' "$raw_branch" | tr '[:lower:]' '[:upper:]')"

    case "$choice_upper" in
      ""|1|MAIN)
        BRANCH="main"
        BRANCH_KIND="existing"
        return 0
        ;;
      2)
        while :; do
          say ""
          say "Existing branch name (e.g. develop, feature/login):"
          printf '> '
          IFS= read -r raw_existing_branch
          BRANCH="$(trim "$raw_existing_branch")"
          if valid_branch_name "$BRANCH"; then
            BRANCH_KIND="existing"
            return 0
          fi
          say "That branch name is not valid. Use letters, numbers,"
          say "dashes, underscores, slashes. No spaces."
        done
        ;;
      3|NEW)
        while :; do
          say ""
          say "New branch name (e.g. update-homepage, feature/login):"
          printf '> '
          IFS= read -r raw_new_branch
          BRANCH="$(trim "$raw_new_branch")"
          if valid_branch_name "$BRANCH"; then
            BRANCH_KIND="new"
            return 0
          fi
          say "That branch name is not valid. Use letters, numbers,"
          say "dashes, underscores, slashes. No spaces."
        done
        ;;
      *)
        # Backward-compatible shortcut: typing an existing branch name directly
        # still works, but numeric menu choices are never mistaken for names.
        BRANCH="$raw_branch"
        BRANCH_KIND="existing"
        if valid_branch_name "$BRANCH"; then
          return 0
        fi
        say "That branch name is not valid. Choose 1, 2, 3, or type a branch name."
        ;;
    esac
  done
}

# ----------------------------------------------------------------------------
# STEP 4b — FOLDER INTELLIGENCE
# Decide whether the SOURCE folder's contents should be:
#   - placed at the root of the repo (flat), OR
#   - placed inside a subfolder that keeps its original folder name.
# ----------------------------------------------------------------------------
detect_top_level_layout() {
  local top_count top_items top_one
  # Count non-hidden top-level entries inside SOURCE
  shopt -s dotglob nullglob
  TOP=("$SOURCE"/*)
  top_count="${#TOP[@]}"
  shopt -u dotglob nullglob

  # Heuristic:
  # - If SOURCE contains EXACTLY ONE subdirectory that itself holds all
  #   the meaningful files, that subdirectory is probably the real
  #   "project folder" and the user dropped a wrapper folder by accident.
  #   We should treat the inner folder's name as the target subfolder.
  # - If SOURCE contains MULTIPLE top-level items (mix of files and
  #   folders, or several files), it is the project root itself -> flat.
  # - If SOURCE contains a single obvious project-folder name (src, public,
  #   app, etc.) sitting next to nothing else, treat the dropped folder's
  #   own basename as the subfolder.

  TARGET_SUBDIR=""
  UPLOAD_MODE="flat"

  if [ "$top_count" -eq 1 ] && [ -d "${TOP[0]}" ]; then
    top_one="$(basename "${TOP[0]}")"
    # The user dropped a wrapper folder containing one real folder.
    # Offer to upload that inner folder UNDER its own name in the repo.
    say ""
    say "STEP 4b - WHERE IN THE REPO"
    say "You dropped:  $SOURCE_LABEL/"
    say "Inside it there is a single folder called:  $top_one/"
    say "How should this be added to GitHub?"
    say "  1) Put the contents of '$top_one' at the ROOT of $BRANCH."
    say "     (Files like index.html, README.md land at the top level.)"
    say "  2) Keep '$top_one' as a subfolder inside the repository."
    say "     (Files land under: $top_one/index.html, $top_one/README.md)"
    printf 'Choose 1 or 2: '
    local choice
    IFS= read -r choice
    case "$choice" in
      1) UPLOAD_MODE="flat" ;;
      2) UPLOAD_MODE="subfolder"; TARGET_SUBDIR="$top_one" ;;
      *)
        say "Did not catch that - defaulting to option 1 (root)."
        UPLOAD_MODE="flat"
        ;;
    esac
    return 0
  fi

  if [ "$top_count" -ge 1 ]; then
    # Multiple items (or a single file) -> looks like a project root.
    say ""
    say "STEP 4b - WHERE IN THE REPO"
    say "You dropped:  $SOURCE_LABEL/  ($FILE_TOTAL files inside)"
    say "How should this be added to GitHub on '$BRANCH'?"
    say "  1) Add the contents at the ROOT of '$BRANCH'."
    say "     Files keep their current paths relative to $SOURCE_LABEL."
    say "     Example: $SOURCE_LABEL/src/app.js  ->  src/app.js"
    say "  2) Place everything inside a NEW subfolder named"
    say "     '$SOURCE_LABEL' at the root of '$BRANCH'."
    say "     Example: $SOURCE_LABEL/src/app.js  ->  $SOURCE_LABEL/src/app.js"
    printf 'Choose 1 or 2: '
    local choice2
    IFS= read -r choice2
    case "$choice2" in
      1) UPLOAD_MODE="flat" ;;
      2) UPLOAD_MODE="subfolder"; TARGET_SUBDIR="$SOURCE_LABEL" ;;
      *)
        say "Did not catch that - defaulting to option 1 (root)."
        UPLOAD_MODE="flat"
        ;;
    esac
    return 0
  fi

  # Empty case (should not happen because FILE_TOTAL > 0 already).
  UPLOAD_MODE="flat"
}

choose_existing_branch_mode() {
  if [ "$BRANCH_KIND" != "existing" ]; then
    # A new branch is always a clean snapshot of the uploaded source tree.
    MODE="replace"
    return 0
  fi

  while :; do
    say ""
    say "STEP 4c - WHAT HAPPENS ON '$BRANCH'"
    say "  1) ADD or UPDATE my files. Keep everything else that is"
    say "     already on '$BRANCH'."
    say "  2) REPLACE everything on '$BRANCH' with my files. Anything"
    say "     currently on '$BRANCH' that I am NOT uploading will be deleted."
    printf 'Choose 1 or 2: '
    IFS= read -r CHOICE
    case "$CHOICE" in
      1) MODE="keep"; return 0 ;;
      2) MODE="replace"; return 0 ;;
      *) say "Please choose 1 or 2." ;;
    esac
  done
}

configure_branch_target() {
  gather_branch
  detect_top_level_layout
  choose_existing_branch_mode
}

# ----------------------------------------------------------------------------
# STEP 5 — TOKEN (with retry + help)
# ----------------------------------------------------------------------------
gather_token() {
  local raw_token
  while :; do
    say ""
    say "STEP 5 - GITHUB TOKEN"
    say "Paste your GitHub token. It stays hidden while typing and is"
    say "NEVER written to disk."
    say ""
    print_token_help
    printf 'Token (paste here, then Enter): '
    IFS= read -r -s TOKEN
    say ""
    TOKEN="$(trim "$TOKEN")"
    if [ -n "$TOKEN" ]; then
      return 0
    fi
    say "The token was blank. Try again (or press Ctrl+C to quit)."
  done
}

# ----------------------------------------------------------------------------
# STEP 6 — VERIFY (with real retry/cancel behavior)
# ----------------------------------------------------------------------------
verify_access() {
  while :; do
    if api_call GET "/user" && [ "$API_STATUS" = "200" ]; then
      break
    fi

    if [ "$API_STATUS" = "000" ]; then
      say "Could not reach GitHub right now (network problem)."
      if retry_or_cancel "Try GitHub again with the same token?"; then
        continue
      fi
      return 1
    fi

    say "GitHub did not accept that token (status $API_STATUS)."
    say "Common reasons:"
    say "  - Token expired or was revoked."
    say "  - Token is a 'Fine-grained' token without repo access."
    say "  - Token was copied with extra spaces."
    say "  - You used 'github_pat_' but did not grant repository access."
    say "GitHub's message: $(github_message "$API_BODY")"
    if retry_or_cancel "Re-enter the token?"; then
      gather_token
      continue
    fi
    return 1
  done

  while :; do
    if api_call GET "/repos/$OWNER/$REPO" && [ "$API_STATUS" = "200" ]; then
      return 0
    fi

    if [ "$API_STATUS" = "000" ]; then
      say "Could not reach that repository right now (network problem)."
      if retry_or_cancel "Try the repository again?"; then
        continue
      fi
      return 1
    fi

    say "I could not open $OWNER/$REPO with that token (status $API_STATUS)."
    say "Check that:"
    say "  - The GitHub name is spelled exactly (case-sensitive)."
    say "  - The repository name is spelled exactly."
    say "  - The repository belongs to $OWNER (or your account)."
    say "  - The token has repository access."
    say "GitHub's message: $(github_message "$API_BODY")"
    if retry_or_cancel "Re-enter the GitHub name / repository / token?"; then
      gather_owner
      gather_repo
      gather_token
      continue
    fi
    return 1
  done
}

# ----------------------------------------------------------------------------
# STEP 7 — Validate branch (caller provides retry loop)
# ----------------------------------------------------------------------------
validate_branch() {
  if [ "$BRANCH_KIND" = "new" ]; then
    api_call GET "/repos/$OWNER/$REPO/git/ref/heads/$BRANCH" || true
    [ "$API_STATUS" != "200" ] || {
      say "That branch already exists. Run again and use option 2 (existing)."
      return 1
    }
    get_branch_state "main" || {
      say "I could not find 'main' on $OWNER/$REPO."
      say "Create 'main' first on GitHub, then run this again."
      return 1
    }
    SOURCE_BRANCH="main"
  else
    get_branch_state "$BRANCH" || {
      say "I could not find the branch '$BRANCH' on $OWNER/$REPO."
      say "Either create it on GitHub first, or run this again and"
      say "choose NEW (option 3) to make a clean branch with only your uploaded tree."
      return 1
    }
    SOURCE_BRANCH="$BRANCH"
  fi
  return 0
}

# ============================================================================
# RUN THE FLOW
# ============================================================================

gather_files
gather_owner
gather_repo
configure_branch_target
gather_token

if ! verify_access; then
  stop "Cancelled. No project files were uploaded."
fi

while ! validate_branch; do
  if retry_or_cancel "Choose the branch again?"; then
    configure_branch_target
    continue
  fi
  stop "Cancelled. No project files were uploaded."
done

# --- FINAL CONFIRMATION ---
say ""
say "================================================================"
say "FINAL CHECK - read carefully before sending"
say "================================================================"
say "Files:      $SOURCE_LABEL ($FILE_TOTAL files)"
say "GitHub:     $OWNER/$REPO"
say "Branch:     $BRANCH"
if [ "$UPLOAD_MODE" = "subfolder" ]; then
  say "Location:    inside a subfolder named '$TARGET_SUBDIR/'"
else
  say "Location:    at the ROOT of $BRANCH"
fi
if [ "$BRANCH_KIND" = "new" ]; then
  say "What happens: Create $BRANCH with ONLY the uploaded files."
  say "              main is used only as commit history; its file tree"
  say "              is NOT inherited into the new branch."
elif [ "$MODE" = "keep" ]; then
  say "What happens: Add or update these files on $BRANCH. Everything"
  say "              else already on $BRANCH stays untouched."
else
  say "What happens: REPLACE everything on $BRANCH with these files."
  say "              Files you are NOT uploading will be DELETED from $BRANCH."
fi
say "================================================================"
say "  1) SEND NOW"
say "  2) CANCEL (nothing will be sent)"
printf 'Choose 1 or 2: '
IFS= read -r FINAL
[ "$FINAL" = "1" ] || stop "Cancelled. Nothing was sent."

# --- UPLOAD LOOP (with retry on transient failure) ---
upload_all_files() {
  : > "$WORK_DIR/entries.json"
  ENTRY_COUNT=0
  CURRENT=0
  local local_file rel_path link_target encoded file_mode file_sha
  while IFS= read -r -d '' LOCAL_FILE; do
    CURRENT=$((CURRENT + 1))
    REL_PATH="${LOCAL_FILE#"$SOURCE"/}"
    [ "$REL_PATH" != "$LOCAL_FILE" ] || REL_PATH="$(basename "$LOCAL_FILE")"

    # Apply subfolder prefix if requested
    if [ "$UPLOAD_MODE" = "subfolder" ] && [ -n "$TARGET_SUBDIR" ]; then
      REL_PATH="$TARGET_SUBDIR/$REL_PATH"
    fi

    printf '\rSending %d of %d: %s' "$CURRENT" "$FILE_TOTAL" "$REL_PATH"

    if [ -L "$LOCAL_FILE" ]; then
      LINK_TARGET="$(readlink "$LOCAL_FILE")" || {
        say ""; say "Could not read $REL_PATH."
        return 1
      }
      ENCODED="$(printf '%s' "$LINK_TARGET" | base64 | tr -d '\r\n')"
      FILE_MODE="120000"
    else
      ENCODED="$(base64 < "$LOCAL_FILE" | tr -d '\r\n')"
      FILE_MODE="100644"
      case "$(uname -s 2>/dev/null || true)" in MINGW*|MSYS*|CYGWIN*) ;; *) [ -x "$LOCAL_FILE" ] && FILE_MODE="100755" ;; esac
    fi

    printf '{"encoding":"base64","content":"%s"}' "$ENCODED" > "$WORK_DIR/request.json"

    local attempts=0
    while :; do
      attempts=$((attempts + 1))
      api_call POST "/repos/$OWNER/$REPO/git/blobs" "$WORK_DIR/request.json" || {
        if [ "$attempts" -lt 3 ]; then
          sleep 2
          continue
        fi
        say ""; say "Connection failed while uploading $REL_PATH."
        return 1
      }
      if [ "$API_STATUS" = "201" ]; then
        break
      fi
      if [ "$attempts" -lt 3 ]; then
        sleep 2
        continue
      fi
      say ""; say "GitHub rejected $REL_PATH: $(github_message "$API_BODY")"
      return 1
    done

    FILE_SHA="$(first_sha "$API_BODY")"
    [ -n "$FILE_SHA" ] || { say ""; say "GitHub did not confirm $REL_PATH."; return 1; }
    append_tree_entry "$REL_PATH" "$FILE_MODE" "$FILE_SHA"
  done < "$FILE_LIST"
  say ""
  return 0
}

while :; do
  if upload_all_files; then
    break
  fi
  if retry_or_cancel "Some files were not uploaded. Retry the whole file upload?"; then
    continue
  fi
  stop "Send cancelled. No branch/ref was changed."
done

# Re-read the branch immediately before making the final change.
if [ "$BRANCH_KIND" = "new" ]; then
  get_branch_state "main" || stop "main changed or became unavailable before the final send. Nothing was published."
else
  get_branch_state "$BRANCH" || stop "$BRANCH changed or became unavailable before the final send. Nothing was published."
fi

# Tree semantics:
# - NEW branch: exact uploaded tree only (main is parent history, NOT base_tree).
# - EXISTING + keep: inherit current branch tree and overlay uploaded entries.
# - EXISTING + replace: exact uploaded tree only.
if [ "$BRANCH_KIND" = "existing" ] && [ "$MODE" = "keep" ]; then
  printf '{"base_tree":"%s","tree":[' "$BASE_TREE_SHA" > "$WORK_DIR/request.json"
else
  printf '{"tree":[' > "$WORK_DIR/request.json"
fi
cat "$WORK_DIR/entries.json" >> "$WORK_DIR/request.json"
printf ']}' >> "$WORK_DIR/request.json"

api_call POST "/repos/$OWNER/$REPO/git/trees" "$WORK_DIR/request.json" || stop "The connection stopped before the final send."
[ "$API_STATUS" = "201" ] || stop "GitHub could not prepare the files: $(github_message "$API_BODY")"
NEW_TREE_SHA="$(first_sha "$API_BODY")"
[ -n "$NEW_TREE_SHA" ] || stop "GitHub did not confirm the file set."

MESSAGE="Upload $SOURCE_LABEL"
printf '{"message":"%s","parents":["%s"],"tree":"%s"}' "$(json_escape "$MESSAGE")" "$PARENT_SHA" "$NEW_TREE_SHA" > "$WORK_DIR/request.json"
api_call POST "/repos/$OWNER/$REPO/git/commits" "$WORK_DIR/request.json" || stop "The connection stopped before the final send."
[ "$API_STATUS" = "201" ] || stop "GitHub could not make the update: $(github_message "$API_BODY")"
NEW_COMMIT_SHA="$(first_sha "$API_BODY")"
[ -n "$NEW_COMMIT_SHA" ] || stop "GitHub did not confirm the update."

if [ "$BRANCH_KIND" = "new" ]; then
  printf '{"ref":"refs/heads/%s","sha":"%s"}' "$(json_escape "$BRANCH")" "$NEW_COMMIT_SHA" > "$WORK_DIR/request.json"
  api_call POST "/repos/$OWNER/$REPO/git/refs" "$WORK_DIR/request.json" || stop "The connection stopped while creating the new branch."
  [ "$API_STATUS" = "201" ] || stop "GitHub could not create the new branch: $(github_message "$API_BODY")"
else
  printf '{"sha":"%s","force":false}' "$NEW_COMMIT_SHA" > "$WORK_DIR/request.json"
  api_call PATCH "/repos/$OWNER/$REPO/git/refs/heads/$BRANCH" "$WORK_DIR/request.json" || stop "The connection stopped during the final send."
  [ "$API_STATUS" = "200" ] || stop "GitHub stopped the update: $(github_message "$API_BODY")"
fi

# Verify GitHub now points the requested branch at the commit/tree we created.
api_call GET "/repos/$OWNER/$REPO/git/ref/heads/$BRANCH" ||   stop "Upload may have completed, but GitHub branch verification could not run. Check '$BRANCH' before using it."
[ "$API_STATUS" = "200" ] ||   stop "Upload may have completed, but GitHub did not return '$BRANCH' for verification."
PUBLISHED_SHA="$(first_sha "$API_BODY")"
[ "$PUBLISHED_SHA" = "$NEW_COMMIT_SHA" ] ||   stop "Verification failed: '$BRANCH' does not point to the commit this tool just created."

api_call GET "/repos/$OWNER/$REPO/git/commits/$NEW_COMMIT_SHA" ||   stop "Branch commit exists, but its tree could not be verified."
[ "$API_STATUS" = "200" ] ||   stop "Branch commit exists, but GitHub did not return it for tree verification."
PUBLISHED_TREE_SHA="$(tree_sha_from_commit "$API_BODY")"
[ "$PUBLISHED_TREE_SHA" = "$NEW_TREE_SHA" ] ||   stop "Verification failed: published commit tree does not match the prepared upload tree."

say ""
say "================================================================"
say "DONE - your files are on GitHub."
say "================================================================"
say "Repository: https://github.com/$OWNER/$REPO"
say "Branch:     $BRANCH"
if [ "$UPLOAD_MODE" = "subfolder" ]; then
  say "Subfolder:  $TARGET_SUBDIR/"
fi
say "Token handling: kept in memory only; this script did not write it to a file."
say "Questions? bndr.labs@gmail.com"
say "================================================================"
