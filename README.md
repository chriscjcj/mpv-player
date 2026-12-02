# mpv for my Macs, signed and notarized

This repo keeps the [mpv](https://mpv.io) media player up to date on all my Macs as a
normal, double-clickable app that opens without any security warnings.

**The short version:** once a week, my build Mac checks whether mpv has a new release.
If it does, it takes mpv's own ready-made Mac app, signs it with my Apple Developer ID,
has Apple approve it ("notarize" it), checks it thoroughly, and publishes it here as a
[release](../../releases). My Homebrew tap
([chriscjcj/homebrew-tap](https://github.com/chriscjcj/homebrew-tap)) then points at it,
so every Mac gets it with the normal `brew upgrade`.

---

## On every Mac: install and update

**Install (once per Mac).** Paste these into Terminal one at a time:

```bash
brew tap chriscjcj/tap
```
```bash
brew trust chriscjcj/tap
```
```bash
brew install --cask chriscjcj/tap/mpv
```

The second command tells Homebrew this tap is mine and safe to use; Homebrew refuses
taps it hasn't been told to trust.

**If that Mac still has an old mpv**, remove it **before** installing (it's fine if these say "not installed"):

```bash
brew uninstall --cask stolendata-mpv
```
```bash
brew uninstall --formula mpv
```

My mpv settings in `~/.config/mpv` are never touched by any of this.

**Updating:** nothing special. Whenever I run my usual

```bash
brew upgrade
```

Homebrew sees the new version in my tap and installs it. Each Mac automatically gets the
right version for its chip (Apple Silicon or Intel).

**Requirement:** macOS 15 (Sequoia) or newer. That's what mpv's own builds need.

---

## How the weekly run works (build Mac only)

Every Monday at 9:00 (if the Mac is asleep then, it runs when it wakes; if it's switched
off, the next week catches up), `build-mpv.sh run` does this:

1. **Look for a new version.** It compares mpv's latest release with the latest one I've
   published. If they're the same, it stops quietly. Most weeks end here.
2. **Download** mpv's official ready-made app for each chip (Apple Silicon and Intel).
3. **Sign** every piece of code inside the app with my Developer ID, inside-out: first
   the ~112 libraries mpv brings along, then the app itself. Apple's stricter "hardened
   runtime" is switched on, plus two permissions mpv's Lua scripting engine (LuaJIT)
   needs (see `entitlements.plist`).
4. **Check the signatures** (`codesign --verify --deep --strict`), and that every
   library really carries my signature.
5. **Notarize:** send the app to Apple, wait for approval (usually about a minute), and
   attach Apple's approval ticket to the app ("stapling"), so it's recognised even offline.
6. **Ask Gatekeeper** (`spctl --assess`). It must say *"accepted, Notarized Developer ID"*.
7. **Test-run** the finished app: it must start, and LuaJIT must work.
8. **Upload as a hidden draft release**, then **download it again exactly like another
   Mac would**, mark it as "downloaded from the internet", and ask Gatekeeper again.
   Only if that passes does the release become public.
9. **Update the cask** (the small recipe file in my tap that tells Homebrew the version,
   where to download, and the checksum) and push it.
10. **Notify me** with a Mac notification: "published" on success, or what went wrong.

If **any** step fails, the run stops right there with a clear message and nothing is
published. A half-finished draft release may be left on GitHub; it's invisible to Homebrew.

---

## Running it by hand

From this folder (`cd ~/Documents/GitHub/mpv-player`):

| Command | What it does |
|---|---|
| `./build-mpv.sh check` | Shows the newest mpv, the last version I published, and whether the weekly schedule is installed. Changes nothing. |
| `./build-mpv.sh run` | The real thing, same as the weekly run. Stops quietly if nothing is new. |
| `./build-mpv.sh test-sign` | Downloads, signs and checks the app. Publishes nothing. Add `intel` to test the Intel version. |
| `./build-mpv.sh test-notarize` | Same, plus Apple's notarization and the Gatekeeper check. Publishes nothing. |
| `./build-mpv.sh update-tap` | Rewrites the cask for the latest published version and pushes it. |
| `./build-mpv.sh install-schedule` | Installs (or updates) the weekly schedule. |
| `./build-mpv.sh remove-schedule` | Turns the weekly schedule off. |

### Logs

Every run writes a readable log to `~/Library/Logs/mpv-build/` (the 30 most recent are
kept). To open the folder:

```bash
open ~/Library/Logs/mpv-build
```

---

## Changing settings

Settings live in [`config.sh`](config.sh): repo names, which chips to build, which
macOS version of mpv's build to start from, and the weekly day and time.

**Important:** the weekly job doesn't run the files in this folder directly (see "Why a
copy?" below). After changing **anything** in this folder, run:

```bash
./build-mpv.sh install-schedule
```

`./build-mpv.sh check` tells you if you forgot.

---

## If something fails

You'll get a notification saying "mpv build FAILED" and the reason. The log has the details.
Common causes:

| Message mentions | What to do |
|---|---|
| *notarization login … not in the keychain*, or Apple rejects the login | The app-specific password stopped working. This happens if my Apple Account password changes, or the password was revoked. Make a new one (see "Setting up a build Mac", steps 2 and 3). |
| *no 'Developer ID Application' certificate* | The certificate expired (they last 5 years) or isn't in the keychain. Create a new one in Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application. |
| Apple did not approve the app | The log includes Apple's own explanation. My Developer Program membership may have lapsed, or mpv changed something that needs a new permission. |
| *gh is not logged in* / *could not push* | Log in again: `gh auth login`, then `gh auth setup-git`. |
| *could not download … from mpv's release page* | mpv may have renamed their Mac downloads. Look at their [latest release](https://github.com/mpv-player/mpv/releases/latest) and adjust `asset_name` in `build-mpv.sh`. |
| *another run is already in progress* | If nothing is actually running (e.g. the Mac crashed mid-run): `rm -rf ~/Library/Caches/mpv-build/.lock` |

After fixing the cause, run `./build-mpv.sh run` by hand to catch up.

---

## Setting up a build Mac (only if replacing this one)

1. Install Xcode (from the App Store), [Homebrew](https://brew.sh), and the gh tool:
   ```bash
   brew install gh
   ```
2. Make sure the **Developer ID Application** certificate is in the keychain:
   ```bash
   security find-identity -v -p codesigning
   ```
   One line should say `Developer ID Application: … (975V33ZCW4)`.
3. Create an **app-specific password** at <https://account.apple.com> → Sign-In and
   Security → App-Specific Passwords, then store it in the keychain (paste the
   app-specific password when asked):
   ```bash
   xcrun notarytool store-credentials "mpv-notary" --apple-id "chris@chris.lc" --team-id "975V33ZCW4"
   ```
4. Log in to GitHub and let git use that login:
   ```bash
   gh auth login
   ```
   ```bash
   gh auth setup-git
   ```
5. Get this repo and turn on the schedule:
   ```bash
   git clone https://github.com/chriscjcj/mpv-player.git ~/Documents/GitHub/mpv-player
   ```
   ```bash
   cd ~/Documents/GitHub/mpv-player && ./build-mpv.sh install-schedule
   ```
6. Remove the schedule from the old build Mac (`./build-mpv.sh remove-schedule`), so two
   Macs don't race each other.

---

## Where the secrets are

Nothing secret is in this repo.

- **Apple notarization login:** in the macOS keychain, under the name `mpv-notary`.
- **Signing certificate:** in the macOS keychain.
- **GitHub login:** held by the gh tool, in the macOS keychain.

---

## Files

| File | What it is |
|---|---|
| `build-mpv.sh` | The script that does everything. |
| `config.sh` | Settings (no secrets). |
| `entitlements.plist` | The extra permissions the signed app gets: LuaJIT needs two. |
| `mpv-build.launchd.plist` | Template for the weekly schedule; `install-schedule` fills it in. |

---

## Background: decisions and lessons learned

- **Why mpv's ready-made build instead of compiling it?** I compared it with Homebrew's
  mpv: it has every feature Homebrew's has plus a few more (DVD/CD playback, text-mode
  video), and it carries all its own libraries. Compiling it ourselves would add a lot of
  steps that can break, and wouldn't give an Intel version for free.
- **Why separate Apple Silicon and Intel downloads instead of one "universal" app?** mpv
  publishes them separately, and Homebrew picks the right one for each Mac automatically.
- **Why does LuaJIT need two permissions?** With the hardened runtime on, macOS
  force-quits any app that creates runnable code on the fly unless allowed. Tested:
  with only the first permission, mpv was killed as soon as a Lua script got busy.
- **Why a copy?** macOS doesn't let background jobs read the Documents folder, so
  `install-schedule` copies the script and settings to
  `~/Library/Application Support/mpv-build`, and the schedule runs that copy.
- **Why is the test-run after stapling?** Once an app has been opened, macOS stops
  background jobs from changing it, which made attaching Apple's ticket fail. So the
  app is finished completely before it's ever opened.
- **Why did Homebrew drop the old cask?** It wasn't signed by a real developer or approved
  by Apple, so Gatekeeper blocked it, and Homebrew removed casks like that on 2026-09-01.
