# Releasing Burrow

A release is one tag push. The [release workflow](../.github/workflows/release.yml) then:

1. runs the tests,
2. builds a universal (Apple silicon and Intel) `Burrow.app`, signed with Developer ID and the hardened runtime,
3. notarizes and staples the app, packs it into `Burrow-<version>.dmg`, and notarizes and staples the DMG,
4. drafts a GitHub Release with the DMG and generated release notes,
5. signs the DMG for Sparkle and uploads `appcast.xml`, which the app's update feed reads,
6. publishes the release, and
7. updates `Casks/burrow.rb` in [esaiaswestberg/homebrew-burrow](https://github.com/esaiaswestberg/homebrew-burrow).

## Making a release

```bash
git tag v1.0.0
```

```bash
git push origin v1.0.0
```

- The version comes from the tag. The build number, which Sparkle compares to decide what's newer, is the commit count × 1000 plus the release workflow's run number. It goes up with every release, even when a final release is tagged on the same commit as its release candidate. (1.0.0-rc.1 and 1.0.0 predate this and share build 13, so an rc.1 install skips 1.0.0 and updates to the next release.)
- A tag with a suffix, such as `v1.1.0-beta.1`, becomes a pre-release. The cask isn't updated, and the update feed keeps serving the last full release, because it lives at `releases/latest/download/appcast.xml`.
- If a step fails after the draft was created, delete the draft release before re-running the workflow.

## One-time setup: repository secrets

Add these under **Settings → Secrets and variables → Actions** in this repository, or with `gh secret set NAME`. The workflow checks for all of them first and names any that are missing.

| Secret | What it is |
|---|---|
| `DEVELOPER_ID_P12` | Your Developer ID Application certificate and private key, as a base64 `.p12` |
| `DEVELOPER_ID_P12_PASSWORD` | The password you gave the `.p12` when exporting it |
| `NOTARY_KEY_P8` | An App Store Connect API key (the contents of `AuthKey_XXXXXXXXXX.p8`) |
| `NOTARY_KEY_ID` | That key's ID |
| `NOTARY_ISSUER_ID` | Your team's issuer ID |
| `SPARKLE_PRIVATE_KEY` | The private half of Burrow's update signing key |
| `TAP_GITHUB_TOKEN` | A token that can push to the tap repository |

### Developer ID certificate

1. If you don't have a **Developer ID Application** certificate yet, create one in Xcode (**Settings → Accounts → Manage Certificates → + → Developer ID Application**) or at [developer.apple.com/account/resources/certificates](https://developer.apple.com/account/resources/certificates).
   If Xcode refuses with "only the Account Holder" even though you are the Account Holder, create it on the website instead: make a request with Keychain Access → **Certificate Assistant → Request a Certificate From a Certificate Authority** (saved to disk), upload it under **+ → Developer ID Application (G2 Sub-CA)**, and import the downloaded `.cer`. If double-clicking the `.cer` fails with error -25294, import it from Terminal with `security import developerID_application.cer -k ~/Library/Keychains/login.keychain-db`.
   Without Xcode, macOS may also lack Apple's intermediate certificate, and the identity then shows as not trusted (`security find-identity -v -p codesigning` lists 0 valid identities). Import [DeveloperIDG2CA.cer](https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer) from [Apple's certificate authority page](https://www.apple.com/certificateauthority/) the same way.
2. In Keychain Access, find it under **My Certificates**, expand it to check the private key is there, right-click the certificate and choose **Export…**. Save it as a `.p12` with a strong password.
3. Store both:

   ```bash
   base64 -i DeveloperID.p12 | gh secret set DEVELOPER_ID_P12
   ```

   ```bash
   gh secret set DEVELOPER_ID_P12_PASSWORD
   ```

4. Delete the exported `.p12` file afterwards.

### Notarization key

1. In [App Store Connect → Users and Access → Integrations → App Store Connect API](https://appstoreconnect.apple.com/access/integrations/api), create a **Team Key** with the **Developer** role.
2. Download the `.p8` file (Apple lets you do this only once) and note the **Key ID** and the **Issuer ID** shown above the list.
3. Store them:

   ```bash
   gh secret set NOTARY_KEY_P8 < AuthKey_XXXXXXXXXX.p8
   ```

   ```bash
   gh secret set NOTARY_KEY_ID
   ```

   ```bash
   gh secret set NOTARY_ISSUER_ID
   ```

### Sparkle update key

Updates are signed with an Ed25519 key. The public half is `SUPublicEDKey` in [Support/Info.plist](../Support/Info.plist); every copy of Burrow out there checks updates against it.

The private half was generated with the release setup and saved to `~/.burrow-release/sparkle-private-key.txt` (readable only by you).

```bash
gh secret set SPARKLE_PRIVATE_KEY < ~/.burrow-release/sparkle-private-key.txt
```

**Back it up** somewhere safe, such as your password manager. If it's lost, existing installs can't verify new updates, and users would have to download the next version by hand. To also keep it in your login Keychain the way Sparkle's own tools expect, run Sparkle's `generate_keys -f ~/.burrow-release/sparkle-private-key.txt`.

To check that the key matches the app, sign any file with Sparkle's `sign_update --ed-key-file` and verify the signature with the public key in `Info.plist`.

### Tap token

The workflow's own token can only write to this repository, so the cask update needs another one:

1. Create a [fine-grained personal access token](https://github.com/settings/personal-access-tokens/new) with access to **only** `esaiaswestberg/homebrew-burrow` and the **Contents: Read and write** permission. Give it an expiry you'll remember to renew.
2. Store it:

   ```bash
   gh secret set TAP_GITHUB_TOKEN
   ```

## Checking a release

```bash
spctl --assess --type execute --verbose /Applications/Burrow.app
```

```bash
codesign --verify --deep --strict --verbose=2 /Applications/Burrow.app
```

The first should report `source=Notarized Developer ID`. To test updating, install the previous release, then use **Check for Updates…**.

## Local builds

`make app` builds an ad-hoc signed `build/Burrow.app` for your Mac only. It has no update feed, so it never offers to replace itself with a release. The same scripts the workflow uses can be run by hand:

- `scripts/bundle.sh`, with `UNIVERSAL=1`, `VERSION` and `SIGN_IDENTITY`
- `scripts/make-dmg.sh`
- `scripts/notarize.sh`, which needs the `NOTARY_*` variables
- `scripts/make-appcast.py`
- `scripts/make-cask.sh`
