#!/bin/bash
# build-mpv.sh: takes mpv's official ready-made Mac build, signs it with your
# Developer ID, has Apple notarize it, checks it, publishes it as a GitHub
# release and updates your Homebrew tap. Run "./build-mpv.sh help" for usage.

set -Eeuo pipefail
# Any unexpected error stops the run with a clear message instead of silently.
trap 'fail "unexpected error in build-mpv.sh at line $LINENO (command: $BASH_COMMAND)"' ERR

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=config.sh
source "$HERE/config.sh"
ENTITLEMENTS="$HERE/entitlements.plist"
UPSTREAM_REPO="mpv-player/mpv"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# ---------------------------------------------------------------- helpers

say()    { printf '%s  %s\n' "$(date '+%H:%M:%S')" "$*"; }
step()   { printf '\n%s  ===== %s =====\n' "$(date '+%H:%M:%S')" "$*"; }
notify() { osascript -e "display notification \"${2//\"/}\" with title \"${1//\"/}\"" >/dev/null 2>&1 || true; }
fail() {
	printf '\n%s  FAILED: %s\n' "$(date '+%H:%M:%S')" "$*" >&2
	[ -n "${LOG_FILE:-}" ] && printf '%s  Full log: %s\n' "$(date '+%H:%M:%S')" "$LOG_FILE" >&2
	notify "mpv build FAILED" "$* (log in ~/Library/Logs/mpv-build)"
	exit 1
}

start_log() {
	mkdir -p "$LOG_DIR"
	LOG_FILE="$LOG_DIR/$(date '+%Y-%m-%d_%H%M%S')_$1.log"
	exec > >(tee -a "$LOG_FILE") 2>&1
	# keep the 30 most recent logs
	ls -1t "$LOG_DIR"/*.log 2>/dev/null | tail -n +31 | while read -r old; do rm -f "$old"; done
	say "Log file: $LOG_FILE"
}

take_lock() {
	mkdir -p "$WORK_DIR"
	if ! mkdir "$WORK_DIR/.lock" 2>/dev/null; then
		fail "another run is already in progress (if not, delete $WORK_DIR/.lock)"
	fi
	trap 'rm -rf "$WORK_DIR/.lock"' EXIT
}

upstream_version()  { gh release view -R "$UPSTREAM_REPO" --json tagName -q .tagName | sed 's/^v//'; }
published_version() { gh release view -R "$RELEASE_REPO" --json tagName -q .tagName 2>/dev/null | sed 's/^v//' || true; }
asset_name()        { echo "mpv-v$1-macos-$MACOS_BUILD-$2.zip"; }  # version chip
release_zip_name()  { echo "mpv-$1-$2.zip"; }                    # version chip
app_dir()           { echo "$WORK_DIR/$1/$2/mpv.app"; }          # version chip

# The SHA-1 fingerprint of your Developer ID Application certificate.
signing_identity() {
	security find-identity -v -p codesigning |
		awk -v team="($TEAM_ID)" '/Developer ID Application/ && index($0, team) && !found { print $2; found=1 }'
}

# Every piece of executable code inside the app, except the main program.
inner_code() {
	local app="$1" f
	find "$app" -type f ! -path "$app/Contents/MacOS/mpv" | while read -r f; do
		case "$(file -b "$f")" in *Mach-O*) echo "$f" ;; esac
	done
}

# Run a command but give up after N seconds (so a hung test can't block the run).
with_timeout() { local secs="$1"; shift; timeout "$secs" "$@"; }

# ---------------------------------------------------------------- the steps

# Step 2: download mpv's ready-made build for one chip and unpack it.
fetch() {
	local ver="$1" chip="$2" dir asset
	dir="$WORK_DIR/$ver/$chip"
	asset="$(asset_name "$ver" "$chip")"
	step "Download mpv $ver for $chip ($asset)"
	rm -rf "$dir"; mkdir -p "$dir/download"
	gh release download "v$ver" -R "$UPSTREAM_REPO" -p "$asset" -D "$dir/download" ||
		fail "could not download $asset from mpv's release page"
	ditto -x -k "$dir/download/$asset" "$dir/download/unzipped"
	if [ -f "$dir/download/unzipped/mpv.tar.gz" ]; then
		tar -xzf "$dir/download/unzipped/mpv.tar.gz" -C "$dir"
	elif [ -d "$dir/download/unzipped/mpv.app" ]; then
		mv "$dir/download/unzipped/mpv.app" "$dir/"
	fi
	local app; app="$(app_dir "$ver" "$chip")"
	[ -d "$app" ] || fail "the download did not contain mpv.app (mpv may have changed how they package it)"
	local got; got="$(defaults read "$app/Contents/Info.plist" CFBundleShortVersionString)"
	[ "$got" = "$ver" ] || fail "downloaded app says version $got, expected $ver"
	local want_arch; [ "$chip" = arm ] && want_arch=arm64 || want_arch=x86_64
	lipo -archs "$app/Contents/MacOS/mpv" | grep -qw "$want_arch" ||
		fail "downloaded $chip app is not built for $want_arch"
	say "OK: mpv.app $got ($want_arch), $(du -sh "$app" | cut -f1)"
}

# Step 3: sign everything inside the app, inside-out, with hardened runtime.
sign() {
	local app="$1" id count
	step "Sign $app"
	id="$(signing_identity)"
	[ -n "$id" ] || fail "no 'Developer ID Application' certificate for team $TEAM_ID in your keychain"
	xattr -cr "$app"                      # clear download marks and Finder clutter
	find "$app" -name .gitkeep -delete   # stray empty placeholder files that codesign rejects
	count="$(inner_code "$app" | wc -l | tr -d ' ')"
	say "Signing $count libraries inside the app..."
	inner_code "$app" | tr '\n' '\0' |
		xargs -0 -n 20 codesign --force --timestamp --options runtime --sign "$id" 2>&1 |
		{ grep -v 'replacing existing signature' || true; } ||
		fail "signing the libraries inside the app failed"
	say "Signing the app itself (with entitlements)..."
	codesign --force --timestamp --options runtime --entitlements "$ENTITLEMENTS" --sign "$id" "$app" 2>&1 |
		{ grep -v 'replacing existing signature' || true; } ||
		fail "signing mpv.app failed"
	say "OK: signed $count libraries and the app"
}

# Step 5a: check the signatures.
verify_signature() {
	local app="$1" ver="$2" chip="$3" f bad=0
	step "Check signatures of $chip app"
	codesign --verify --deep --strict --verbose=2 "$app" 2>&1 | tail -2 ||
		fail "codesign --verify failed for the $chip app"
	while read -r f; do
		local info; info="$(codesign -dv "$f" 2>&1)"
		if ! echo "$info" | grep -q "TeamIdentifier=$TEAM_ID" || ! echo "$info" | grep -q 'flags=.*runtime'; then
			say "NOT properly signed: ${f#"$app"/}"; bad=1
		fi
	done < <(inner_code "$app"; echo "$app")
	[ "$bad" = 0 ] || fail "some code in the $chip app is not signed with your ID and hardened runtime"
	say "OK: every piece of code is signed by team $TEAM_ID with hardened runtime"
}

# Step 5c: check the signed app actually runs, LuaJIT included.
# Run this only AFTER stapling: once an app has been opened, macOS stops
# background jobs (like the weekly schedule) from changing it.
test_run() {
	local app="$1" ver="$2" chip="$3"
	step "Test-run the signed $chip app"
	local runner=""; [ "$chip" = intel ] && runner="arch -x86_64"
	local exe="$app/Contents/MacOS/mpv"
	local v; v="$(with_timeout 60 $runner "$exe" --no-config --version 2>&1 | head -1)" || true
	echo "$v" | grep -q "mpv v$ver" || fail "signed $chip app did not start properly: $v"
	say "OK: $v"
	# LuaJIT needs the allow-jit entitlement under the hardened runtime; prove it works.
	local test_lua="$WORK_DIR/jit-test.lua"
	cat > "$test_lua" <<'LUA'
local s = 0
for i = 1, 20000000 do s = s + i % 7 end
print("JITTEST " .. tostring(jit and jit.version) .. " jit-on=" .. tostring(jit and jit.status()) .. " sum=" .. s)
mp.command("quit")
LUA
	local out; out="$(with_timeout 60 $runner "$exe" --no-config --idle=yes --vo=null --ao=null \
		--script="$test_lua" 2>&1 | { grep JITTEST || true; })" || true
	echo "$out" | grep -q 'jit-on=true' || fail "LuaJIT does not work in the signed $chip app: ${out:-no output}"
	say "OK: ${out#*JITTEST }"
}

# Step 4: send the app to Apple, wait for approval, staple the ticket on.
notarize() {
	local app="$1" chip="$2" dir upload out status sub
	dir="$(dirname "$app")"; upload="$dir/notarize-upload.zip"
	step "Notarize $chip app with Apple (usually takes 1-10 minutes)"
	rm -f "$upload"
	ditto -c -k --keepParent "$app" "$upload"
	out="$(xcrun notarytool submit "$upload" --keychain-profile "$NOTARY_PROFILE" \
		--wait --timeout 2h --output-format json 2>&1)" || true
	status="$(echo "$out" | plutil -extract status raw -o - - 2>/dev/null || echo unknown)"
	sub="$(echo "$out" | plutil -extract id raw -o - - 2>/dev/null || echo)"
	say "Apple's answer: $status (submission $sub)"
	if [ "$status" != "Accepted" ]; then
		echo "$out"
		[ -n "$sub" ] && xcrun notarytool log "$sub" --keychain-profile "$NOTARY_PROFILE" || true
		fail "Apple did not approve the $chip app (status: $status)"
	fi
	rm -f "$upload"
	# Apple's ticket can take a little while to become available after approval,
	# so try stapling a few times before giving up.
	local try
	for try in 1 2 3 4 5 6; do
		xcrun stapler staple "$app" && break
		[ "$try" = 6 ] && fail "stapling the approval ticket to the $chip app failed 6 times"
		say "Ticket not available yet (try $try of 6); waiting 30 seconds..."
		sleep 30
	done
	xcrun stapler validate "$app" || fail "stapled ticket on the $chip app is not valid"
	say "OK: notarized and stapled"
}

# Step 5b: Gatekeeper's verdict, the same check a Mac makes when you open the app.
gatekeeper_check() {
	local app="$1" label="$2" out
	out="$(spctl --assess --type execute -vv "$app" 2>&1)" || true
	echo "$out"
	echo "$out" | grep -q ': accepted' && echo "$out" | grep -q 'source=Notarized Developer ID' ||
		fail "Gatekeeper does not accept the $label"
	say "OK: Gatekeeper accepts the $label (Notarized Developer ID)"
}

# Zip the finished app for publishing; prints nothing but the zip path.
package() {
	local app="$1" ver="$2" chip="$3" zip
	zip="$WORK_DIR/$ver/$(release_zip_name "$ver" "$chip")"
	rm -f "$zip"
	ditto -c -k --keepParent "$app" "$zip"
	echo "$zip"
}

# Steps 6 + 5c: upload as a hidden draft release, download it again as another
# Mac would, check it with Gatekeeper, and only then make the release public.
publish() {
	local ver="$1" tag="v$1" chip zips=""
	step "Upload release $tag to $RELEASE_REPO (as a hidden draft first)"
	if gh release view "$tag" -R "$RELEASE_REPO" >/dev/null 2>&1; then
		fail "release $tag already exists in $RELEASE_REPO"
	fi
	for chip in $CHIPS; do zips="$zips $WORK_DIR/$ver/$(release_zip_name "$ver" "$chip")"; done
	# shellcheck disable=SC2086
	gh release create "$tag" -R "$RELEASE_REPO" --draft --title "mpv $ver" \
		--notes "mpv $ver from mpv's official Mac builds, signed with Developer ID and notarized by Apple. Install with: brew install --cask $(tap_name)/mpv" \
		$zips || fail "uploading the release failed"

	step "Download the draft release again and check it like a fresh Mac would"
	local check="$WORK_DIR/$ver/download-check"; rm -rf "$check"; mkdir -p "$check"
	for chip in $CHIPS; do
		local name; name="$(release_zip_name "$ver" "$chip")"
		gh release download "$tag" -R "$RELEASE_REPO" -p "$name" -D "$check" ||
			fail "could not download $name back from GitHub"
		[ "$(shasum -a 256 < "$check/$name")" = "$(shasum -a 256 < "$WORK_DIR/$ver/$name")" ] ||
			fail "downloaded $name differs from what was uploaded"
		mkdir -p "$check/$chip"; ditto -x -k "$check/$name" "$check/$chip"
		# Mark it "downloaded from the internet", exactly like a browser or Homebrew does
		xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;$(uuidgen)" "$check/$chip/mpv.app"
		codesign --verify --deep --strict "$check/$chip/mpv.app" || fail "downloaded $chip app fails codesign --verify"
		gatekeeper_check "$check/$chip/mpv.app" "downloaded $chip app"
	done

	gh release edit "$tag" -R "$RELEASE_REPO" --draft=false --latest || fail "could not make the release public"
	say "OK: release $tag is public: https://github.com/$RELEASE_REPO/releases/tag/$tag"
}

# Checksum of a published release file, as GitHub reports it (what Homebrew will download).
release_sha() {
	gh release view "v$1" -R "$RELEASE_REPO" --json assets \
		-q ".assets[] | select(.name == \"$(release_zip_name "$1" "$2")\") | .digest" | sed 's/^sha256://'
}

tap_name() { echo "${TAP_REPO%%/*}/${TAP_REPO#*/homebrew-}"; }

# Step 7: write the new version and checksums into the cask and push it.
update_tap() {
	local ver="$1" tapdir="$WORK_DIR/tap" chip sha
	step "Update cask in $TAP_REPO"
	if [ ! -d "$tapdir/.git" ]; then
		gh repo clone "$TAP_REPO" "$tapdir" || fail "could not download the tap repo $TAP_REPO"
	fi
	git -C "$tapdir" pull --ff-only --quiet || fail "could not update the local copy of $TAP_REPO"
	mkdir -p "$tapdir/Casks"

	for chip in $CHIPS; do
		[ -n "$(release_sha "$ver" "$chip")" ] || fail "release v$ver has no $(release_zip_name "$ver" "$chip") to point the cask at"
	done

	# Build the chip-specific lines of the cask (Homebrew's preferred layout).
	local n=0 head="" sha_line="" arch_dep="" url_chip
	for chip in $CHIPS; do n=$((n + 1)); done
	if [ "$n" = 1 ]; then
		sha="$(release_sha "$ver" "$CHIPS")"
		sha_line="  sha256 \"$sha\""
		[ "$CHIPS" = arm ] && arch_dep="  depends_on arch: :arm64" || arch_dep="  depends_on arch: :x86_64"
		url_chip="$CHIPS"
	else
		local a i
		a="$(release_sha "$ver" arm)"; i="$(release_sha "$ver" intel)"
		head="  arch arm: \"arm\", intel: \"intel\"
"
		sha_line="  sha256 arm:   \"$a\",
         intel: \"$i\""
		url_chip='#{arch}'
	fi

	{
		echo "# This file is written automatically by build-mpv.sh in $RELEASE_REPO. Don't edit by hand."
		echo 'cask "mpv" do'
		[ -n "$head" ] && echo "$head"
		echo "  version \"$ver\""
		echo "$sha_line"
		echo
		echo "  url \"https://github.com/$RELEASE_REPO/releases/download/v#{version}/mpv-#{version}-$url_chip.zip\""
		echo '  name "mpv"'
		echo '  desc "Media player (official mpv build, signed and notarized)"'
		echo '  homepage "https://mpv.io/"'
		echo
		echo '  depends_on macos: :sequoia'
		[ -n "$arch_dep" ] && echo "$arch_dep"
		echo
		echo '  app "mpv.app"'
		echo '  binary "#{appdir}/mpv.app/Contents/MacOS/mpv"'
		echo 'end'
	} > "$tapdir/Casks/mpv.rb"
	cat "$tapdir/Casks/mpv.rb"

	git -C "$tapdir" add Casks/mpv.rb
	if git -C "$tapdir" diff --cached --quiet; then
		say "Cask already up to date"
	else
		git -C "$tapdir" commit --quiet -m "mpv $ver" || fail "could not record the cask change"
		git -C "$tapdir" push --quiet origin HEAD || fail "could not push the cask change to $TAP_REPO"
		say "OK: cask updated to $ver and pushed"
	fi
}

# Check everything the run needs is in place before spending time on it.
preflight() {
	step "Check setup"
	command -v gh >/dev/null || fail "the gh tool is not installed (brew install gh)"
	gh auth status >/dev/null 2>&1 || fail "gh is not logged in to GitHub (run: gh auth login)"
	[ -n "$(signing_identity)" ] || fail "no 'Developer ID Application' certificate for team $TEAM_ID in the keychain"
	xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
		fail "notarization login '$NOTARY_PROFILE' is not in the keychain (see README: one-time setup)"
	say "OK: gh logged in, certificate found, notarization login found"
}

# Build one chip's app all the way to a checked, notarized zip.
build_chip() {
	local ver="$1" chip="$2" app
	app="$(app_dir "$ver" "$chip")"
	fetch "$ver" "$chip"
	sign "$app"
	verify_signature "$app" "$ver" "$chip"
	notarize "$app" "$chip"
	step "Gatekeeper check of the notarized $chip app"
	gatekeeper_check "$app" "$chip app"
	test_run "$app" "$ver" "$chip"
	local zip; zip="$(package "$app" "$ver" "$chip")"
	say "OK: ready to publish: $zip"
}

# ---------------------------------------------------------------- commands

cmd_run() {
	start_log run
	take_lock
	step "Look for a new mpv release"
	local up pub chip
	up="$(upstream_version)" || fail "could not reach GitHub to look up mpv's latest release"
	pub="$(published_version)"
	say "Latest mpv release: $up   Last published by you: ${pub:-none yet}"
	if [ "$up" = "$pub" ]; then
		say "Nothing new. Stopping."
		return 0
	fi
	for chip in $CHIPS; do
		if ! gh release view "v$up" -R "$UPSTREAM_REPO" --json assets -q '.assets[].name' |
			grep -x "$(asset_name "$up" "$chip")" >/dev/null; then
			say "mpv $up is out, but its $chip Mac build isn't posted yet. Will try again next time."
			return 0
		fi
	done
	preflight
	for chip in $CHIPS; do build_chip "$up" "$chip"; done
	publish "$up"
	update_tap "$up"
	rm -rf "$WORK_DIR/$up"
	step "Done"
	say "mpv $up is published. Every Mac gets it with: brew upgrade"
	notify "mpv $up published" "Signed, notarized and in your tap. Run brew upgrade to install."
}

# Everything except publishing, so each part can be tried safely.
cmd_test() {
	local stop_after="$1" chip="${2:-arm}" ver app
	start_log "test-$stop_after"
	take_lock
	ver="${3:-$(upstream_version)}"
	app="$(app_dir "$ver" "$chip")"
	step "TEST run up to '$stop_after' for mpv $ver ($chip). Nothing will be published."
	fetch "$ver" "$chip"
	sign "$app"
	verify_signature "$app" "$ver" "$chip"
	if [ "$stop_after" = sign ]; then
		test_run "$app" "$ver" "$chip"
	else
		preflight
		notarize "$app" "$chip"
		step "Gatekeeper check of the notarized $chip app"
		gatekeeper_check "$app" "$chip app"
		test_run "$app" "$ver" "$chip"
		say "OK: ready to publish: $(package "$app" "$ver" "$chip")"
	fi
	step "TEST finished successfully"
}

cmd_check() {
	local up pub
	up="$(upstream_version)"; pub="$(published_version)"
	echo "Latest mpv release:      $up"
	echo "Last published by you:   ${pub:-none yet}"
	if [ "$up" = "$pub" ]; then echo "Up to date."; else echo "A new version would be built on the next run."; fi
	schedule_status
	local last; last="$(ls -1t "$LOG_DIR"/*_run.log 2>/dev/null | head -1 || true)"
	[ -n "$last" ] && echo "Last scheduled/real run:  $(tail -1 "$last" | cut -c11-) ($(basename "$last"))"
	return 0
}

# ---------------------------------------------------------------- schedule

# macOS doesn't let background jobs read the Documents folder, so the schedule
# runs an installed copy of the script kept in ~/Library/Application Support.
INSTALL_DIR="$HOME/Library/Application Support/mpv-build"
SCHEDULE_LABEL="com.$GITHUB_USER.mpv-build"
SCHEDULE_PLIST="$HOME/Library/LaunchAgents/$SCHEDULE_LABEL.plist"
INSTALLED_FILES="build-mpv.sh config.sh entitlements.plist mpv-build.launchd.plist"

cmd_install_schedule() {
	local f days
	step "Install weekly schedule"
	mkdir -p "$INSTALL_DIR" "$LOG_DIR" "$(dirname "$SCHEDULE_PLIST")"
	for f in $INSTALLED_FILES; do cp "$HERE/$f" "$INSTALL_DIR/$f"; done
	chmod +x "$INSTALL_DIR/build-mpv.sh"
	sed -e "s|__LABEL__|$SCHEDULE_LABEL|g" \
		-e "s|__SCRIPT__|$INSTALL_DIR/build-mpv.sh|g" \
		-e "s|__WEEKDAY__|$SCHEDULE_WEEKDAY|g" \
		-e "s|__HOUR__|$SCHEDULE_HOUR|g" \
		-e "s|__LOG_DIR__|$LOG_DIR|g" \
		"$HERE/mpv-build.launchd.plist" > "$SCHEDULE_PLIST"
	plutil -lint -s "$SCHEDULE_PLIST" || fail "the schedule file is not valid"
	launchctl bootout "gui/$(id -u)/$SCHEDULE_LABEL" 2>/dev/null || true
	launchctl bootstrap "gui/$(id -u)" "$SCHEDULE_PLIST" || fail "macOS would not load the schedule"
	days=(Sunday Monday Tuesday Wednesday Thursday Friday Saturday)
	say "OK: copied the script and settings to $INSTALL_DIR"
	say "OK: mpv check scheduled every ${days[$SCHEDULE_WEEKDAY]} at ${SCHEDULE_HOUR}:00"
	say "After changing anything in this folder, run this command again to update the installed copy."
}

cmd_remove_schedule() {
	launchctl bootout "gui/$(id -u)/$SCHEDULE_LABEL" 2>/dev/null || true
	rm -f "$SCHEDULE_PLIST"
	rm -rf "$INSTALL_DIR"
	say "OK: weekly schedule removed"
}

# Tell the user if the installed copy is older than the files in this folder.
schedule_status() {
	local f stale=""
	if ! launchctl print "gui/$(id -u)/$SCHEDULE_LABEL" >/dev/null 2>&1; then
		echo "Weekly schedule:         NOT installed (run: ./build-mpv.sh install-schedule)"
		return 0
	fi
	echo "Weekly schedule:         installed (day $SCHEDULE_WEEKDAY at ${SCHEDULE_HOUR}:00; 0 = Sunday)"
	[ "$HERE" = "$INSTALL_DIR" ] && return 0
	for f in $INSTALLED_FILES; do cmp -s "$HERE/$f" "$INSTALL_DIR/$f" || stale="$stale $f"; done
	[ -z "$stale" ] || echo "NOTE: the scheduled copy is out of date ($stale). Run: ./build-mpv.sh install-schedule"
}

usage() {
	cat <<EOF
Usage: ./build-mpv.sh <command>

  run                 The real thing: if mpv has a new release, build, sign,
                      notarize, check, publish it and update the Homebrew tap.
                      This is what the weekly schedule runs.
  check               Show the latest mpv version, the last one you published,
                      and whether the weekly schedule is installed.
  install-schedule    Install (or update) the weekly schedule. Run it again
                      after changing anything in this folder.
  remove-schedule     Turn the weekly schedule off.
  test-sign [chip]    Download, sign and check the app. Publishes nothing.
  test-notarize [chip]  Same, plus notarize with Apple and check with Gatekeeper.
                      chip is "arm" (default) or "intel".
  update-tap [version]  Rewrite the cask for an already-published version
                      (default: the latest one) and push it to the tap.
  help                Show this help.

Logs: $LOG_DIR
EOF
}

case "${1:-help}" in
	run)           cmd_run ;;
	check)         cmd_check ;;
	install-schedule) cmd_install_schedule ;;
	remove-schedule)  cmd_remove_schedule ;;
	update-tap)    start_log update-tap; update_tap "${2:-$(published_version)}" ;;
	test-sign)     cmd_test sign "${2:-arm}" "${3:-}" ;;
	test-notarize) cmd_test notarize "${2:-arm}" "${3:-}" ;;
	*)             usage ;;
esac
