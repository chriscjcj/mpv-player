# Settings for build-mpv.sh. Nothing secret belongs in this file.

# Your GitHub account, the repo that holds the finished apps (as releases),
# and your Homebrew tap repo (it must be named "homebrew-something").
GITHUB_USER="chriscjcj"
RELEASE_REPO="chriscjcj/mpv-player"
TAP_REPO="chriscjcj/homebrew-tap"

# Your Apple Developer team ID. The script uses it to find your
# "Developer ID Application" certificate in the keychain.
TEAM_ID="975V33ZCW4"

# Name under which your notarization login is stored in the keychain
# (created once with "xcrun notarytool store-credentials").
NOTARY_PROFILE="mpv-notary"

# Which chips to build for: "arm" (Apple Silicon), "intel", or both.
CHIPS="arm intel"

# Which of mpv's ready-made Mac builds to start from. mpv publishes one per
# macOS version; the lowest number runs on the most Macs (that version and newer).
MACOS_BUILD="15"

# When the weekly check runs: day of week (0 = Sunday, 1 = Monday ... 6 = Saturday)
# and hour (0-23). After changing these, run: ./build-mpv.sh install-schedule
SCHEDULE_WEEKDAY="1"
SCHEDULE_HOUR="9"

# Where downloads and work-in-progress go, and where run logs are written.
WORK_DIR="$HOME/Library/Caches/mpv-build"
LOG_DIR="$HOME/Library/Logs/mpv-build"
