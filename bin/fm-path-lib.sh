#!/usr/bin/env bash
# fm-path-lib.sh - THE single owner of the MSYS <-> native path boundary.
#
# THE PROBLEM. firstmate's shell is MSYS/Git Bash and speaks POSIX paths
# (/e/Waselni/..., /tmp/...). Several of its helpers are NATIVE Windows programs -
# node, above all - and a native program cannot read an MSYS path. It does not
# error, either; it guesses:
#
#     node -e 'console.log(require("fs").realpathSync("/tmp"))'   ->  E:\tmp
#     node -e 'console.log(require("fs").realpathSync("/e/Waselni"))' -> ENOENT
#
# `/tmp` silently became `E:\tmp` - a path that is not the temp directory and does
# not exist. So a hook that hands node `--root /e/... --home /tmp/...` gets a policy
# that cannot locate either, and the pretool guards FAIL OPEN: a command they exist
# to DENY is allowed, quietly. That is the whole class of Windows bug this port keeps
# meeting - nothing errors, the answer is just wrong.
#
# fm_path_native converts at that boundary and nowhere else. Paths stay POSIX
# everywhere inside the shell (where every other tool expects them) and are
# translated only in the argv handed to a native program.
#
# On POSIX both functions are the identity, so call sites need no platform branch.

fm_path_is_windows() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  return 1
}

# fm_path_native: <posix-path> -> the form a NATIVE Windows program understands.
# Falls back to the input unchanged when cygpath is unavailable or fails, so this can
# never be the thing that breaks a call.
fm_path_native() {  # <path>
  local p=$1
  [ -n "$p" ] || return 0
  if fm_path_is_windows; then
    cygpath -w "$p" 2>/dev/null || printf '%s' "$p"
    return 0
  fi
  printf '%s' "$p"
}

# fm_path_posix: the reverse - a native path (E:\x, C:/x) back to MSYS form. Used
# when a native program HANDS BACK a path that the shell then has to compare against
# its own POSIX paths.
fm_path_posix() {  # <path>
  local p=$1
  [ -n "$p" ] || return 0
  if fm_path_is_windows; then
    cygpath -u "$p" 2>/dev/null || printf '%s' "$p"
    return 0
  fi
  printf '%s' "$p"
}
