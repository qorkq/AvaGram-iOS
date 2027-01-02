# AvaGram for iPhone

AvaGram is an independent client based on the [Telegram for iOS project](https://github.com/TelegramMessenger/Telegram-iOS/tree/99f0824af4da32e73a74baf66a0f438e5d11f9a0). It is unaffiliated with Telegram.

This repository contains the changed client files, original artwork, build scripts and synthetic tests. `AvaGram/Tools/prepare.sh` reconstructs the source tree from the commit in `AvaGram/Tools/pin.txt`, its submodules and this overlay. Upstream files and dependencies retain their individual licenses. See the [upstream instructions](https://github.com/TelegramMessenger/Telegram-iOS/blob/99f0824af4da32e73a74baf66a0f438e5d11f9a0/README.md).

The archive runs on the device. It cannot recover messages it never received or files it never obtained. The optional calling service requires a separate deployment. This checkout has a reserved placeholder host. Obtain your own [application ID](https://core.telegram.org/api/obtaining_api_id) and review the [API terms](https://core.telegram.org/api/terms) before connecting to Telegram. Features that alter receipt, presence or disappearing-media behavior can violate those terms. Use synthetic data for testing.

Includes client features adapted from [Jerkgram 1.3.1](https://github.com/jerkgram/Jerkgram-iOS/tree/9310c218dcab1a28bced9382088135b43ee646e9). See the [attribution and GPL notice](AvaGram/Licenses/NOTICE.md). AvaGram keeps its own bundle identifier, encrypted device vault and calling service. The optional in-chat history and its backups use a separate store. No Jerkgram analytics module or signing credentials are included.

## Test and build

The workflows run manually on the public repository's main branch. The client workflow uses placeholder credentials, has read-only repository permissions and requires no Apple account. A device build produces an unsigned, encrypted template. The default Xcode 27.1 host supports both targets. The optional `macos-26-intel` host is a compatibility build for iPhones with a single display. It cross-compiles the arm64 device app using Xcode 26.6. The disposable checkout uses the upstream layout without iOS 27.1 fold regions and shows an SDK notice for the debug SIM diagnostic. Use the default host for simulator tests and foldable displays. A simulator build runs the chat with synthetic fixtures and a disposable account. No test account, launch hook or chat fixture is built into the device app.

Run `bash AvaGram/Tools/device-test.sh` on macOS to check archive, media and call state. Run `python3 -B AvaGram/Tests/personalize_test.py` with OpenSSL 3 available for offline packaging tests. Run `python3 -B AvaGram/Tests/runtime_config_test.py` on a Mac to verify that the app reads the packaged configuration. It uses synthetic data without contacting Telegram or a calling service.

### Compiler cache

The public ARM workflow can restore a bounded set of Bazel compilation results from the same SDK and platform. Restores prefer the exact client revision, then the same Telegram snapshot, then a previous snapshot. Bazel only reuses outputs with matching action digests. The device and simulator use different keys. Each snapshot is capped at 3.6 GB before compression. Only complete object or module actions and their associated files are selected. App packages, credentials, generated configuration, compiler logs and the runner workspace are excluded. The build remains usable when GitHub has no cache. The first run populates the cache after uploading the artifact. Use the Bazel process summary in the next run to check actual disk cache hits.

### Prepare a device template on a Mac

Use a fresh private directory **outside** this repository and a new pair of files for the recipient. Keep the directory for decryption. The following commands assume GitHub CLI and Homebrew OpenSSL 3.

```bash
umask 077
keys="$(mktemp -d "$HOME/.avagram.XXXXXXXX")"
openssl3="$(brew --prefix openssl@3)/bin/openssl"
"$openssl3" req -x509 -newkey rsa:3072 -nodes -days 14 \
  -keyout "$keys/recipient.key" -out "$keys/recipient.pem" \
  -subj '/CN=AvaGram template recipient'
cert="$(base64 < "$keys/recipient.pem" | tr -d '\n')"
gh workflow run iphone.yml --ref main -f target=ipa -f recipient="$cert"
gh run list --workflow iphone.yml --limit 3
```

Only the public certificate goes to Actions. Never put a private key, account details, call invitation, Telegram parameters or signing identity in a workflow input. Keep the output IPA private as well.

After the run succeeds, substitute the run number shown in the URL for `RUN_ID`, and set your bundle ID and the hostname of your own AvaCall deployment. Use the same bundle ID for subsequent upgrades. Download the artifact within one day.

```bash
gh run download RUN_ID -n iPhone-template -D "$keys/template"
python3 -B AvaGram/Tools/personalize.py --keys "$keys" --artifact "$keys/template" --verify-only
python3 -B AvaGram/Tools/personalize.py --keys "$keys" --artifact "$keys/template" \
  --bundle org.example.MyClient --call-host calls.example.org
```

The local prompt accepts the API ID and hash with hidden input. The tool checks the original checksum and package contents, changes only the main Info.plist and writes a new file to Downloads. It refuses to overwrite an existing IPA. The resulting IPA contains your configuration and requires local signing for installation. No signing certificate is included.


### Fast client checks

The manual **Fast client checks** job parses the Swift overlay, runs the archive, call and cache tests, then runs the upstream dual video model XCTest suite with the overlay applied. It does not sign, package or publish a device application. Use **iOS client** for a new build.
