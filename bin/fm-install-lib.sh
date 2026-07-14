#!/usr/bin/env bash
# fm-install-lib.sh - THE single owner of the install command firstmate prints for
# a missing tool, and of the "am I on Windows" test that shapes it.
#
# It lives in its own file because two consumers need the SAME answer:
#   - bin/fm-bootstrap.sh, which prints `MISSING: <tool> (install: <command>)`;
#   - tests/fm-bootstrap.test.sh, which asserts that exact line.
#
# The tests used to re-spell the install strings as literals. That silently
# encoded a POSIX-only assumption: on Windows every non-npm hint differs (there is
# no brew, and both Go tools' shell installers hard-refuse Windows), so the
# fixtures asserted commands the product would never emit there. Deriving the
# expectation from this one function keeps the tests honest about the BEHAVIOR
# under test - that a missing tool is reported at all - without duplicating a
# platform mapping that would drift.

# fm_is_windows: Git Bash / MSYS2 / Cygwin.
fm_is_windows() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  return 1
}

# install_cmd: how to install <tool> on THIS platform. Returns 1 for a tool with no
# known install command.
#
# The Windows arms are not cosmetic. treehouse and no-mistakes both publish working
# windows-amd64 release archives, but BOTH of their `curl | sh` installers hard-refuse
# Windows in their `uname` case (`darwin|linux)`) - the installer is the gap, not the
# tool. So Windows is pointed at the release asset directly rather than at a shell
# installer that would exit before downloading anything.
install_cmd() {  # <tool>
  # Windows overrides ONLY the tools whose hint genuinely differs, then falls
  # through to the shared table below. That fall-through matters: the npm tools
  # install identically on every platform, and a tool with no Windows story at all
  # (orca is a macOS app) should keep its generic hint rather than be handed an
  # invented Windows command or - worse - no hint at all, which would print an
  # empty `(install: )`.
  if fm_is_windows; then
    case "$1" in
      psmux) echo "choco install psmux"; return 0 ;;
      # node carries a MINIMUM (>=22.18): the Pi extensions are TypeScript and node
      # cannot import a .ts file at all below that. An install hint that just says
      # "install node" is useless to someone who already has one - name the version.
      node) echo "choco install nodejs-lts  # need >=22.18: .ts extensions do not load on older node"; return 0 ;;
      git|gh|curl|jq) echo "choco install $1"; return 0 ;;
      treehouse) echo "download the windows-amd64.zip from https://github.com/kunchenguid/treehouse/releases/latest and put treehouse.exe on PATH  # its install.sh refuses Windows"; return 0 ;;
      no-mistakes) echo "download the windows-amd64.zip from https://github.com/kunchenguid/no-mistakes/releases/latest and put no-mistakes.exe on PATH  # its install.sh refuses Windows"; return 0 ;;
    esac
  fi
  case "$1" in
    node) echo "brew install node  # or the platform's package manager; need >=22.18 so .ts extensions load" ;;
    tmux|git|gh|curl|jq|orca) echo "brew install $1  # or the platform's package manager" ;;
    treehouse) echo "curl -fsSL https://kunchenguid.github.io/treehouse/install.sh | sh" ;;
    no-mistakes) echo "curl -fsSL https://raw.githubusercontent.com/kunchenguid/no-mistakes/main/docs/install.sh | sh" ;;
    gh-axi|chrome-devtools-axi|lavish-axi|flutter-axi) echo "npm install -g $1 && $1 setup hooks" ;;
    tasks-axi|quota-axi) echo "npm install -g $1" ;;
    *) return 1 ;;
  esac
}
