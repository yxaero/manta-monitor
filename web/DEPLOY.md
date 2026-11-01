# Deploying a download page to gridconfigurator.cn

How `web/manta/index.html` got onto `https://www.gridconfigurator.cn/manta/`,
written up so the same steps work for a new page (e.g. `web/rackets/`).

## Layout

- Source lives in this repo at `web/<page-name>/index.html`.
- The live docroot on the server is `/usr/share/nginx/html/<page-name>/`.
- The URL is `https://www.gridconfigurator.cn/<page-name>/`.

There is no deploy script right now. One existed for the `/steam` page
(`web/deploy-steam.sh`, an `rsync`/`scp` wrapper run from MobaXterm's local
terminal) but was deliberately dropped when the page moved to `/manta` — see
commit `f299f1c`: "the upload is being done by hand, so a script that only
restates the same scp is clutter." Uploads since then are manual, via
MobaXterm.

## The trailing-slash gotcha

**Always use and share the URL with a trailing slash:**
`https://www.gridconfigurator.cn/manta/`, not `.../manta`.

The bare path with no trailing slash returns HTTP 200 with a 14-byte body
that is literally the text `error code:404` — not nginx's own 404 page, and
not a redirect to the slashed URL either. That response shape (a raw
lowercase string, no HTML) looks like something in front of nginx — a CDN or
WAF layer — is intercepting that exact path before nginx gets a chance to
301-redirect it, the way a plain nginx directory root normally would. Nobody
has tracked down which layer does this or fixed it; the workaround is just
to never link the bare path. Confirmed working right now:

```
$ curl -sI https://www.gridconfigurator.cn/manta/        # 200, real page
$ curl -sI https://www.gridconfigurator.cn/manta          # 200, "error code:404"
```

Assume the same trap exists for `/rackets` until proven otherwise.

## Steps for a new page

1. **Build the page.** Add `web/rackets/index.html` plus whatever it links
   to (images, PDFs, zips). Keep links relative, like `web/manta/index.html`
   does, so nothing needs editing after upload.

2. **Stage it, if there are binaries to package.** `web/manta/index.html`
   pulls together files from one release's build outputs
   (`Deliverable/Milestone 2/Windows/`, `.../macOS - Native Preview/`,
   `.../Linux/`, etc.) via `web/build-manta-page.ps1 [-Release 'Milestone 2']`,
   which copies everything into `Deliverable/<release>/web-manta` with clean
   lower-case filenames, checks that every link on the page is there and that
   the page's SHA-256 values match the binaries (it stops if not), and zips
   the folder as `manta-site-update-<date>.zip` beside it. The checksums and
   the download sizes on the buttons are written into `index.html` by hand
   for each release. If `rackets` has downloads too, copy that script to
   `web/build-rackets-page.ps1` and adjust the `$map` list; run it with:
   ```
   pwsh -File web/build-rackets-page.ps1
   ```
   If `rackets` is just a page with no binaries, skip staging and upload
   `web/rackets/` directly.

3. **Connect with MobaXterm.** Open the SSH session for the
   gridconfigurator.cn host. Use MobaXterm's **local** terminal (prompt
   shows your PC, not the server) — your Windows drives are mounted there
   under `/drives/`, which is what makes step 4 possible without a separate
   SFTP client.

4. **Copy the files up.** Either drag-and-drop through MobaXterm's SFTP
   panel, or from its local terminal:
   ```
   scp -r "/drives/c/Users/yxaer/Downloads/Manta Hardware Monitor/Deliverable/web-rackets"/* \
       user@host:/usr/share/nginx/html/rackets/
   ```
   (swap in the real user@host, and drop the `Deliverable/web-rackets` part
   of the path if you skipped staging and are uploading `web/rackets/`
   directly). Create the remote directory first if it does not exist yet:
   `ssh user@host "mkdir -p /usr/share/nginx/html/rackets"`.

5. **Match ownership and permissions to the existing `manta` folder**, so
   nginx can actually read the new files:
   ```
   ssh user@host "ls -la /usr/share/nginx/html/manta"       # note owner:group, mode
   ssh user@host "chown -R <owner>:<group> /usr/share/nginx/html/rackets
                  find /usr/share/nginx/html/rackets -type d -exec chmod 755 {} \;
                  find /usr/share/nginx/html/rackets -type f -exec chmod 644 {} \;"
   ```

6. **Verify over HTTPS, with the trailing slash:**
   ```
   curl -I https://www.gridconfigurator.cn/rackets/
   ```
   Look for `200` and, if you want to be sure it is not stale, `curl -s
   .../rackets/ | grep '<title>'` to confirm the page title.

## Things not to assume

- Don't assume the bare `/rackets` path will redirect to `/rackets/` — see
  above. Every link you hand out should already have the trailing slash.
- "The files copied" and "the site serves them" are different claims —
  step 6 is not optional. A wrong owner/permission from step 5, or a stale
  CDN cache, can leave files sitting on disk unread.
