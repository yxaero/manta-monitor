# Fixing "Manta Monitor is not responding" on macOS

A second Mac refused to open the app:

> You can't open the application "Manta Monitor" because it is not responding.

Nothing is hung. This is a runbook: the one-line fix for a Mac that already has
it, the build change that stops it recurring, and what it takes to make the
warning go away for good.

---

## What is actually happening

The shipped binary is universal, and its two halves disagree:

| Slice | Code signature |
|---|---|
| `arm64` | ad-hoc signed, 2840 bytes |
| `x86_64` | none |

Apple's linker ad-hoc signs `arm64` automatically and leaves `x86_64` alone.
`lipo` concatenates the two exactly as they are, and `bundle-mac-host.sh` never
ran `codesign`, so the bundle carried no signature of its own either — which is
why the zip has no `Contents/_CodeSignature/`.

Every file downloaded through a browser gets a `com.apple.quarantine` attribute.
Gatekeeper sees a quarantined app with no usable signature and kills the process
on launch. Manta Monitor is `LSUIElement` — no window, no Dock icon — so it has
nothing to show for itself before it dies, and the Finder describes that silence
as *not responding*.

It reads like a crash. It is a refusal.

That is also why it worked on the Mac it was built on: locally built files are
never quarantined, and that machine is Apple Silicon, where the ad-hoc `arm64`
slice is enough on its own.

---

## 1. Fix a Mac that already has it

In **Terminal**:

```bash
xattr -dr com.apple.quarantine "/Applications/Manta Monitor.app"
```

Then open the app. That clears the flag for that one app and nothing else.

Still refusing, and Xcode command line tools are installed? Sign it in place:

```bash
codesign --force --deep --sign - "/Applications/Manta Monitor.app"
```

`--sign -` is an *ad-hoc* signature: it has no certificate and identifies nobody.
It exists to make the code loadable, not to vouch for it.

---

## 2. Fix the build

Already done in `scripts/bundle-mac-host.sh`, which now ends with:

```bash
chmod -R u+rwX,go+rX "$APP"
codesign --force --timestamp=none --sign - "$APP/Contents/Resources/manta-sensors"
codesign --force --timestamp=none --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
```

The helper is signed before the bundle: signing a bundle seals what is inside
it, so anything nested has to be signed first or the outer signature is stale
the moment it is written.

The `chmod` is unrelated to signing but was worth fixing while here — `cp -R`
had been carrying `ui/` across at mode 700, readable only by the account that
did the build.

**Rebuild on the Mac:**

```bash
bash scripts/bundle-mac-host.sh --universal
```

The last lines should read:

```
   dist/native/Manta Monitor.app: valid on disk
   dist/native/Manta Monitor.app: satisfies its Designated Requirement
```

Anything else means the signing failed and the output should not be shipped.

---

## 3. Verify before shipping

```bash
cd dist/native

# both slices signed now?
codesign -dv --verbose=4 "Manta Monitor.app" 2>&1 | grep -E 'Identifier|Format|Signature'

# does Gatekeeper accept it?
spctl --assess --type execute --verbose "Manta Monitor.app"
```

`spctl` will say **rejected (source=no usable signature)** — expected, and not a
failure of this step. Ad-hoc signing does not satisfy Gatekeeper; only
notarization does. What you are checking here is that `codesign -dv` reports a
signature at all, and that the verify in step 2 passed.

The honest test is a different Mac: copy the zip to one that has never seen the
app, download it through a browser so it gets quarantined, and open it. It
should show the ordinary "Apple could not verify" dialog rather than dying
silently.

---

## 4. Re-zip and republish

Use `ditto`, not the Finder's Compress or plain `zip`:

```bash
cd dist/native
ditto -c -k --sequesterRsrc --keepParent "Manta Monitor.app" "manta-monitor-macos.zip"
```

`ditto` is Apple's own archiver and preserves the bundle's metadata and
signature intact. Plain `zip` can flatten details that `codesign --verify` then
rejects on the other end.

Then replace the file on the site and update the checksum, since the page
publishes SHA-256 for every download:

```bash
shasum -a 256 manta-monitor-macos.zip
```

Put the new hash into `web/manta/index.html` (the `manta-monitor-macos.zip` row),
re-stage with `pwsh -File web/build-manta-page.ps1`, and upload. The staging
script re-checks every hash against the page and says **NOT IN PAGE** if one was
forgotten.

---

## 5. Making the warning actually go away

Everything above makes the app *launchable*. It does not stop macOS saying
**"Apple could not verify Manta Monitor is free of malware."** Only notarization
does, and that needs a paid Apple Developer account.

It also matters more than it used to. On **macOS 15 (Sequoia) and later,
right-click → Open no longer bypasses Gatekeeper** — the only route is System
Settings → Privacy & Security → Open Anyway, which is three steps further from
where the user is looking and reads much more alarming.

What it takes:

1. **Apple Developer Program**, 99 USD/year.
2. A **Developer ID Application** certificate from the developer portal.
3. Sign with the hardened runtime and the entitlements already written for this
   app in `build/entitlements.mac.plist`:

   ```bash
   codesign --force --options runtime \
            --entitlements build/entitlements.mac.plist \
            --sign "Developer ID Application: YOUR NAME (TEAMID)" \
            "dist/native/Manta Monitor.app/Contents/Resources/manta-sensors"

   codesign --force --options runtime \
            --entitlements build/entitlements.mac.plist \
            --sign "Developer ID Application: YOUR NAME (TEAMID)" \
            "dist/native/Manta Monitor.app"
   ```

4. **Submit for notarization** and wait for Apple:

   ```bash
   ditto -c -k --sequesterRsrc --keepParent \
         "dist/native/Manta Monitor.app" "notarize.zip"

   xcrun notarytool submit notarize.zip \
         --apple-id you@example.com \
         --team-id TEAMID \
         --password APP_SPECIFIC_PASSWORD \
         --wait
   ```

   `APP_SPECIFIC_PASSWORD` is generated at appleid.apple.com, not your Apple ID
   password.

5. **Staple** the ticket to the app, then re-zip. A zip cannot be stapled; the
   `.app` inside it is what carries the ticket:

   ```bash
   xcrun stapler staple "dist/native/Manta Monitor.app"
   ditto -c -k --sequesterRsrc --keepParent \
         "dist/native/Manta Monitor.app" "manta-monitor-macos.zip"
   ```

6. Confirm — this time it should pass:

   ```bash
   spctl --assess --type execute --verbose "dist/native/Manta Monitor.app"
   # accepted, source=Notarized Developer ID
   ```

`build/entitlements.mac.plist` already carries what this app needs, including
`disable-library-validation`, because `manta-sensors` `dlopen()`s libIOReport
and SkyLight at runtime. It deliberately does **not** sandbox: App Sandbox
forbids the `IOServiceOpen()` on AppleSMC that every temperature reading depends
on, which is why Developer ID is the channel and the Mac App Store is not.

---

## The same problem on Windows

Windows has the identical gap for the identical reason — the `.exe` is unsigned,
so SmartScreen stops it on first run, and downloading it from a website makes
that worse rather than better. The fix is an Authenticode certificate, roughly
1,500–3,000 CNY/year from a Chinese CA.

Neither platform's warning is a bug to be worked around. Both are asking who
signed the binary, and until something does, the honest answer is nobody.
