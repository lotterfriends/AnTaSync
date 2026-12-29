# AnTaSync

Keeps files in sync between Linux, Windows, macOS and Android, end-to-end encrypted, through your own server.
The server can read neither contents nor file names.

> **Early version (0.1).** The encryption uses established algorithms, but nobody independent has reviewed
> it. Sync does not replace a backup.

| Part                       | Folder                                               | Technology                               |
| -------------------------- | ---------------------------------------------------- | ---------------------------------------- |
| Server                     | [`server`](server)                                   | Node.js 26; SQLite, PostgreSQL or MySQL  |
| App for Linux, Windows, macOS and Android | [`app`](app)                          | Flutter                                  |
| Sync engine and command line | [`packages/antasync_core`](packages/antasync_core) | Dart                                     |
| Backups of Home Assistant  | [`custom_components/antasync`](custom_components/antasync) | Python                             |

## What it does

- Changes reach your other devices within seconds while AnTaSync is running there. On Android it syncs about
  every 15 minutes in the background.
- Text and Markdown files can be read and changed right in the app. Other files open in the app that your system uses for them.
- If a file was changed on two devices, both versions are kept.
- You can share folders with others, by link or by email. Everyone can change the files in them, and the server still cannot
  read them.
- Older and deleted versions can be restored for 30 days, unless you delete them earlier to make room. Files that change
  very often can be exempt from this.
- You can send others a link to download a file or folder. It can expire, and the server still cannot read the files.
- Large files travel in chunks of 4 MiB. Only changed chunks are transferred, and interrupted transfers
  continue where they stopped.
- Your own programs can use an API, with keys that only read or also change files, and that expire.
- If many files are suddenly missing, for example because a drive is not mounted, AnTaSync asks before it
  deletes them elsewhere.

## Setting up the server

The server needs a name on the internet or in your own network, and a TLS certificate.

**With Docker** (Caddy gets the certificate automatically):

    cd deploy
    DOMAIN=sync.example.org docker compose up -d
    docker compose exec antasync antasync-server setup-token

**Without Docker**, behind your own reverse proxy or with your own certificate:

    ANTASYNC_DATA=/var/lib/antasync node antasync-server.cjs

`antasync-server.cjs` is a single executable file with everything the server needs except Node.js 26 itself.
It comes with every release. To build it yourself, run `cd server && npm ci && npm run build`. The result is
`server/dist/antasync-server.cjs`.

Only the first device needs the setup token from the file `setup-token` in the data folder. People you invite on the admin page
get a code of their own instead.

| Variable                                | Meaning                                       | Default             |
| --------------------------------------- | --------------------------------------------- | ------------------- |
| `ANTASYNC_DATA`                         | Data folder                                   | `./data`            |
| `ANTASYNC_HOST`, `ANTASYNC_PORT`        | Address and port                              | `127.0.0.1`, `8484` |
| `ANTASYNC_TLS_CERT`, `ANTASYNC_TLS_KEY` | Certificate and key, if there is no proxy     |                     |
| `ANTASYNC_RETENTION_DAYS`               | How long old versions are kept                | `30`                |
| `ANTASYNC_QUOTA_GB`                     | Storage limit for each vault, `0` for none    | `1`                 |
| `ANTASYNC_DATABASE_URL`                 | PostgreSQL or MySQL, see below                | SQLite              |
| `ANTASYNC_HOMEPAGE`                     | `off` hides the homepage                      | `on`                |
| `ANTASYNC_SETUP_TOKEN`                  | Your own setup token, at least 24 characters  | generated           |
| `ANTASYNC_ADMIN_PASSWORD`               | Turns on the page for managing users, see below | off               |
| `ANTASYNC_SMTP_URL`, `ANTASYNC_MAIL_FROM` | Mail server, also on the admin page, see below | off                 |
| `ANTASYNC_URL`                          | Address of the server for the links in invitations to shared folders. Set it if the proxy does not pass on the name, or if the server also answers under names that are not yours | the name in the request |
| `ANTASYNC_LOG_FILE`                     | Also write the messages of the server here, so that they outlast a restart |                     |

The server also delivers the homepage of the project from [`server/site`](server/site) at `/`, for example at
https://antasync.de. The sync protocol is always below `/v1`. If your server should not show a page to visitors, set
`ANTASYNC_HOMEPAGE=off`. Only the page behind the links for downloads, `/share/`, is then left.

If you have to name yourself as the operator, put your own pages into the folder `legal` in the data folder, as
`imprint.html` and `privacy.html`, or enter them on the admin page. The homepage then links to them. Changes apply at once.
Scripts, styles inside the pages and content from other servers are blocked.

**Storage limit:** each user has a vault, and each vault may take up 1 GB, or what `ANTASYNC_QUOTA_GB` says. Older versions
and deleted files count until they expire. Everyone sees in the app under **Sync** how much is used, and can delete the older
versions there to make room. When a vault is full, new content stays on the device until there is room. Deletions, downloads
and other devices go on as usual.

To see what the vaults take up, or to give one of them another limit (in GB, `0` for none, or `default`), run this. The server
may be running meanwhile, and follows at once:

    antasync-server quota
    antasync-server quota <vaultId> 5

**If you update a server from before there was a limit,** it applies to the vaults that are already there as well. At the
start, the server names those that are over it. They keep everything, but get no new content until you raise their limit.

Whoever has the setup token can create more than one vault, so keep it to yourself if the limit matters. On the admin page,
you can also limit the number of users and the storage of all together.

**Managing users:** set `ANTASYNC_ADMIN_PASSWORD` to a password of at least 16 characters (letters without accents, digits and
punctuation, no spaces), restart the server, and open `/admin` on it, for example `https://sync.example.org/admin`. There you

- invite people by email. Everyone gets a link and a code of their own, which stands in for the setup token, works once, and
  for 14 days. Whoever uses it is approved at once, with the name, email and storage limit you chose.
- enter the mail server that sends the invitations, and the codes for the page for users. The server checks the login before it
  saves the settings, and shows what the mail server says if something is wrong. You can also send a test email. The settings
  are **not encrypted** in the database, including the password, so better use a mailbox only for this.
- approve new users who used the setup token. Once the password is set, a new vault cannot sync until you let it in. The app shows its user the
  beginning of the vault id, so that you can tell who is who. Vaults that already exist stay approved.
- lock a user, by taking the approval back. The data stays on the server.
- note down name, email and anything else, and change the storage limit.
- limit the whole server, under “Settings”, “Limits”: the number of users, and the storage of all users together, in addition to the limit
  of each user. Users without approval and open invitations count as users. When the storage is used up, new content stays on
  the devices, as with a full vault. A lower limit deletes nothing and locks nobody out.
- delete a user with everything on the server.
- write the legal notice and the privacy policy, under “Settings”, “Legal pages”, or take them from a file.
- read the latest messages of the server, under “Log”. Each takes one line until you click it. With `ANTASYNC_LOG_FILE`, those from before the last start are there
  as well.

Under “Settings”, “Security” you can protect the page further:

- **Passkeys** sign you in with fingerprint, face or PIN instead of the password. They need HTTPS and a server with a name, and
  belong to the name they were made under.
- **One-time codes** from an authenticator app are then needed in addition to the password. After five wrong codes, codes are
  refused for 15 minutes. If you lose the app, sign in with a passkey, or set another password.

Another `ANTASYNC_ADMIN_PASSWORD` ends all sessions, turns the codes off and removes the passkeys. Set them up again afterwards.
Do this as well if someone else may have been on the page.

Name, email and notes are only for you. The apps do not get them, and unlike the files they are **not encrypted** on the server.
They are personal data, so mention them in your privacy policy. Without the password, the page does not exist and new vaults
are approved at once. Vaults that still wait at that point keep waiting.

**Language:** the pages at `/admin` and `/account` are in English and German. They follow the language of the browser, or else are in
English. Users can choose another one when they sign in, and in the settings.

**Page for users:** at `/account`, users can sign in to see their storage and devices, search, look at, edit and download their
files, make and withdraw links for downloads, lock out a device or another browser, or delete everything. It looks like the app, and shows changes from the devices at once. For this, the server has to send email.
Enter the mail server on the admin page, or without that page in the environment. What is entered on the page comes first.

    ANTASYNC_SMTP_URL=smtps://user:password@mail.example.org
    ANTASYNC_MAIL_FROM=AnTaSync <no-reply@example.org>

- `smtp://` works as well, with STARTTLS on port 587. Special characters in user and password must be percent-encoded.
- Users sign in with the email address that you noted down for them on the admin page, and their recovery key. Then they confirm
  that it is them, with a code sent to that address, or if they set it up under “Account” with an authenticator app or a passkey.
  The first code by email also confirms the address. A code by email is always possible, so nobody is locked out by a lost phone.
  If the right recovery key is refused, “Reset sign-in” on the admin page lets the user start over.
- A browser stays signed in until it has not been used for 90 days, and opens the files without asking for the key again, unless the
  user chooses not to have it remembered. Then it is signed out when it is closed, and after 24 hours at the latest. It is listed with the devices, on the page and in the apps, and can be signed out there.
- Files are encrypted for the server as before, and the browser decrypts them with the recovery key.
  The key is not sent to the server, only a value derived from it that the server can check. Still, whoever controls the server also controls this page, and could change it to
  steal the key. The apps do not have this risk. See [docs/SECURITY.md](docs/SECURITY.md).

For a backup, stop the server and copy the data folder, together with a dump of the database if you use PostgreSQL or
MySQL. Both have to be from the same time. Also stop the server while you restore one. The devices notice that the server
is behind, and ask before they compare everything again.

If someone asks you as the operator to delete their data, and no device of theirs is connected any more, delete the user on
the admin page, or run `antasync-server delete-vault <vaultId>`.

### Web hosting with Plesk

The server also runs as a Node.js app of Plesk (Phusion Passenger). It needs Node.js 26 there.

1. Turn on **Node.js** for the domain. The application root is for example `httpdocs`, the startup file
   `antasync-server.cjs`. As document root choose an empty folder below it, such as `httpdocs/public`, because the web
   server delivers everything that is in the document root, and the placeholder page of the web host would hide the
   homepage. If Plesk does not let you change it, the web host has its own setting. At Netcup it is in the Customer
   Control Panel: Products, the web hosting, the domain, “Edit settings”.
2. Set these environment variables. The paths start at the application root, and **the data has to be outside of it**.
   - `ANTASYNC_DATA=../antasync-data`
   - `ANTASYNC_LOG_FILE=../antasync-logs/server.log`, because Plesk does not show the messages of an app.
     You then find them on the admin page under “Log” as well
3. Upload `antasync-server.cjs` to the application root and restart the app. Host, port and certificate are up to Plesk.

**Updating by GitHub Actions:** once this is set up, every state of `main` that passed the tests is uploaded over FTP and
the app is restarted. “Run workflow” on the workflow “CI” does the same by hand. Create the environment `production` in
the settings of the repository, limit it to the branch `main`, and add:

- the secrets `FTP_HOST`, `FTP_USER`, `FTP_PASSWORD` and `FTP_REMOTE_DIR` (the application root, for example `httpdocs`).
  Do not add them as variables, because those show up in the logs, which are public in a public repository.
- the variable `APP_URL` (for example `https://antasync.de`, to check that the server answers afterwards)
- if needed the variables `FTP_PORT`, `FTP_REMOTE_FILE` (another startup file), `FTP_VERIFY_CERT=false` (self-signed certificate) and
  `FTP_INSECURE=true` (FTP without TLS)

If GitHub does not offer environments for the repository, use secrets and variables of the repository instead. The
previous server stays next to the new one as `antasync-server.cjs.prev`.

### PostgreSQL and MySQL

By default the server keeps its database in an SQLite file. **Stay with it unless you have a reason not to.** A database
server does not make syncing faster for a few devices: SQLite answers from within the server, without a connection to
another program, and the contents of the files are not in the database anyway. What limits the speed is mostly the
network and the disk.

PostgreSQL or MySQL are worth it if

- many devices sync at the same time. With SQLite the server handles one query after the other, with a database server
  several at once.
- you already run a database server, with its own backups and monitoring, and want everything in one place.

Between the two there is no difference for AnTaSync. Take the one you know. The apps and the command line always use
SQLite for their own state, whatever the server uses.

To use a database server, create an empty database and name it in `ANTASYNC_DATABASE_URL`. The tables are created at the
first start.

    ANTASYNC_DATABASE_URL=postgres://user:password@db.example.org/antasync?sslmode=verify-full
    ANTASYNC_DATABASE_URL=mysql://user:password@db.example.org/antasync?ssl={"rejectUnauthorized":true}

- Special characters in the password must be percent-encoded.
- The encrypted contents of the files stay in the data folder in any case. The database holds the encrypted names,
  versions and devices.
- Run only one server on a database.
- Decide before you connect the first device: existing data is not carried over from one database to another. Database and
  data folder belong together, and the server does not start with a pair that does not match.
- Without TLS, MySQL 8 only lets the server log in on the same computer. In a private network, for example between
  containers, add `?allowPublicKeyRetrieval=true`.

`deploy/docker-compose.postgres.yml` adds a PostgreSQL server to the setup with Docker:

    DOMAIN=sync.example.org POSTGRES_PASSWORD=$(openssl rand -hex 24) \
      docker compose -f docker-compose.yml -f docker-compose.postgres.yml up -d

Keep the password, for example in the file `.env` next to it, because every later start needs the same one.

## Connecting devices

1. **First device:** open the app, choose “New”, and enter the address and the setup token. If you were invited, open the link
   from the email on your phone, or paste it there. Store the recovery
   key it shows in a safe place.
2. **Every other device:** open “Pair a device” on a connected device. Choose “Pair” on the new one, enter the nine digits and
   the address of the server, and confirm on the connected device. Both have to be online. Or scan the QR code with the camera of the
   new device, which on a PC is the webcam, or paste it as text. The digits need an up-to-date server and app on both sides.
3. **All devices lost:** run `node antasync-server.cjs invite` on the server and choose “Recover” in the app. You
   need the recovery key for this.

All packages are on the page of the [latest release](https://github.com/lotterfriends/AnTaSync/releases/latest).

### Sharing a folder

Everyone who takes part needs a vault of their own on the same server.

1. Open **Files** and choose “Share” in the actions of a folder. On the command line, it is `antasync share Trip --as Anna`.
2. Create a link and send it to the others. Everyone who has it can get in until it expires, so treat it like a key. Or enter an
   email address, and the server sends an invitation, if it can send email.
3. The others open the link on the phone, or paste it under **Sync**, “Shared folders”. The folder then appears among their files.
   They can rename or move it, and yours stays where it is.
4. After an invitation by email, the app of the other person shows a number. Ask for it, for example on the phone, compare it with
   the one you see, and choose “Let in”.

A shared folder takes up the storage of its owner. Sharing deletes the older versions of the files in it. Everyone can leave, and
the owner can remove others or stop sharing. The files then stay with everyone, but changes no longer reach the others.

**Update AnTaSync on all your devices before you share a folder.** An older version does not know shared folders, and
removes the folder from its device. The other devices and the server keep it.

### Updates

The app looks for a newer version in the [releases](https://github.com/lotterfriends/AnTaSync/releases/latest), about twice a day.
When there is one, **Sync** shows it with a number. Nothing is installed until you choose “Install” there. You can also look for
updates yourself, or turn the automatic search off. **Sync** also names the version that is installed.

| Installation     | What happens                                                                                             |
| ---------------- | -------------------------------------------------------------------------------------------------------- |
| Android          | Android asks whether to update the app. The first time, you have to allow AnTaSync to install apps.      |
| AppImage         | The new file takes the place of the old one, and AnTaSync restarts. The folder has to be writable.       |
| `.deb`           | The system asks for your password (with `pkexec`), and AnTaSync restarts.                                |
| `.tar.gz`        | The new version is installed as with `./install.sh`, and AnTaSync restarts.                              |
| Windows          | AnTaSync ends, the installer runs without questions, and AnTaSync starts again.                          |
| macOS            | The browser downloads the disk image. Quit AnTaSync and replace the app in “Applications” yourself.      |

The command `antasync` without the app, and the server, are not updated this way. After an update of the `.deb` or
`.tar.gz`, restart the command if it runs as a service: `systemctl --user restart antasync`.

Version 0.3.0 and earlier cannot do this yet, so install the next version by hand once. You can tell them by **Sync**, which has
no “Look for updates” there.

### Home Assistant

The integration for Home Assistant (2026.10 or later) makes AnTaSync a location for its backups. They are encrypted before they
leave Home Assistant.

1. In Home Assistant, open **Settings**, “Marketplace”, choose “Add from link” and enter `lotterfriends/AnTaSync`. Then
   download AnTaSync there. Or copy the folder `custom_components/antasync` of this repository into the folder
   `custom_components` next to your `configuration.yaml`, and restart Home Assistant.
2. Under **Settings**, “Devices & services”, add the integration AnTaSync, and choose where the backups go:
   - **Storage only for backups** creates a vault of its own, with an invitation link or the setup token. The backups do not end up on
     your other devices, and Home Assistant cannot read your other files. Store the recovery key it shows outside of Home Assistant.
   - **Your existing files** puts them into a folder of your vault, with a pairing code. **Every connected device then
     downloads all backups**, also phones, and Home Assistant gets the key to all your files.
3. Turn on AnTaSync under **Settings**, “System”, “Backups”, as a location for automatic backups.

A vault has room for 1 GB unless the operator changes that, which a few backups can fill. Raise the limit on the
admin page or with `antasync-server quota`, or let Home Assistant keep fewer copies. A backup that Home Assistant deletes frees its room at once.

**If Home Assistant is lost,** set it up anew, add the integration as above and choose “Recover earlier backups”. You need the recovery key
and an invite (`node antasync-server.cjs invite`, with the id of the vault if there are several). If the server has a page for users,
you can also sign in there with the recovery key, download the backup from the folder “Home Assistant”, and upload it while you set up Home
Assistant. Either way, you need the encryption key of Home Assistant as well, which its page for backups shows.

Removing the integration keeps the backups. Do not rename or move them in the app, and do not [share](#sharing-a-folder) their
folder: Home Assistant then no longer lists them, and does not delete them either. You can still download and upload them by hand.

### Your own programs

Every server has an API, and explains it at `/docs/`, for example at https://antasync.de/docs/. There is also an
[OpenAPI file](server/site/docs/openapi.json) and a [client in Python](server/site/docs/example.py) to start from.

1. Sign in on the page for users, open “Account”, “API keys”, and create a key. Choose whether the program may only read files or also
   change them, and when the key ends.
2. Give the program the key and your recovery key. The files stay end-to-end encrypted, so the program has to decrypt them itself.

Remove a key on the same page, or in the app under “Devices”. A key cannot manage devices, links or shared folders, and cannot delete older versions
or the vault. If you turn off both the homepage and the page for users, the server does not show the documentation.

### On a PC

- **Files** shows the synced folder and what is still on its way. Open, add, rename, move and delete files there, or
  bring back older versions. Changes made with any other program are synced just the same.
- **Sync** has the settings. “Change” next to the folder syncs another one, and moves your files there if you like.
  “Appearance” switches between light, dark and the setting of the system. Colors, accent color and font come from
  the system, or on Android 12 and later from the wallpaper.
- “Storage on the server”, also under **Sync**, shows how much room is left. “Make room” deletes older versions and deleted
  files on the server for good. The commands are `antasync storage` and `antasync delete-old-versions`.
- **Files that change very often**, such as databases or logs, can fill up the storage with older versions. Open “Versions”
  of the file and turn off “Keep older versions of this file on the server”. The server then only has the current version, and deletes the older ones
  for good. After a deletion, the last content can still be restored for 30 days. This applies to all devices, and to the
  name of the file: after renaming it, turn it off again. The command is `antasync versioning PATH off`, or `on`. The
  server has to be up to date for this.
- **Download links:** choose “Create a download link” in the menu of a file or folder, in the app or on the page
  for users, and when the link should stop working.
  Anybody with the link can then download the files in the browser, as they are now and without an account. A folder comes as a ZIP file,
  or file by file. The button “Links” in **Files** lists the links, to copy them again or to withdraw them. As long as
  a link works, its files take up room on the server, even if you change or delete them. The key is part of the link, so only send
  it to people who may have the files. The commands are `antasync link PATH --days 7`, `antasync links` and `antasync unlink LINK`. The
  server has to be up to date for this, and to be at the top of its address, as in `https://sync.example.org`.
- “Delete all data on the server”, also under **Sync**, erases your vault on the server for good and for all devices.
  The files in the synced folders stay. The command is `antasync delete-server-data`.
- The **icon in the tray**, or in the menu bar of macOS, shows the state of the sync and opens the app or the folder.
  Closing the window does not stop syncing, “Quit” does. “Icon in the tray” under **Sync** offers it in color, in white
  for dark bars and in black for light ones, on each PC on its own.

### Linux

For x86-64, on Ubuntu 22.04, Debian 12 or anything as recent. There are three packages, take one of them:

| Package                                                      | How to use it                                                 |
| ------------------------------------------------------------ | ------------------------------------------------------------- |
| `antasync-linux-x86_64.AppImage`, for most distributions     | `chmod +x` the file and start it. Needs GTK 3.                |
| `antasync-linux-x86_64.deb`, for Debian, Ubuntu and relatives | `sudo apt install ./antasync-linux-x86_64.deb`                |
| `antasync-linux-x86_64.tar.gz`, without root                 | Unpack it and run `./install.sh`                              |

The last two also contain the command `antasync`.

On GNOME the tray icon needs the extension “AppIndicator and KStatusNotifierItem Support”, which Ubuntu brings along.
Without it everything else works, and starting AnTaSync again brings the window back.

Without a graphical interface:

    antasync create --server https://sync.example.org --folder ~/AnTaSync
    systemctl --user enable --now antasync
    antasync pair
    antasync folder ~/Sync --move                 # sync another folder; stop the service before

### Windows

Needs Windows 10 or 11 with 64 bit. Run `antasync-windows-x64-setup.exe`. It installs AnTaSync for your own user, without
administrator rights. A newer version installs over the old one.

The installer is not signed. Windows therefore shows “Windows protected your PC”: choose “More info”, then “Run anyway”.
If Smart App Control is on, it blocks the installer without this choice.

Windows does not allow some names, such as `a:b.txt`, `what?.txt` or `con.txt`. Files with such names stay on the other
devices, and AnTaSync lists them.

### macOS

Needs macOS 12 or later. `antasync-macos.dmg` is for Apple and Intel processors. Open it and drag AnTaSync into
“Applications”.

The app is not notarized by Apple. macOS therefore blocks the first start:

1. Open AnTaSync and close the message.
2. Open **System Settings > Privacy & Security**, scroll down to “Security” and choose “Open Anyway”. The button is there
   for about an hour.
3. Confirm with your password.

You may have to do this again after an update. macOS asks once whether AnTaSync may access the local network. It needs that
if your server is in your own network.

### Android

Needs Android 11 or later. The app asks for “All files access”, because it syncs any folder of the shared
storage you choose.

## Building and testing

You need Node.js 26 and Flutter 3.50. In addition

- for Linux `clang cmake ninja-build libgtk-3-dev squashfs-tools libayatana-appindicator3-1`,
- for Windows Visual Studio with C++ and Inno Setup 6,
- for macOS Xcode,
- for Android the Android SDK.

    cd server && npm ci && npm test && npm run typecheck && npm run build
    cd packages/antasync_core && dart test        # starts the real server
    cd app && flutter test
    packaging/linux/build.sh                      # .AppImage, .deb and .tar.gz in dist/
    packaging/windows/build.sh                    # the installer, in the Git Bash on Windows
    packaging/macos/build.sh                      # the .dmg, on a Mac
    cd app && flutter build apk --release
    app/tool/test_android.sh                      # on a running emulator
    app/tool/test_camera.sh                       # on Linux with the module v4l2loopback, see the script
    cd home-assistant && uv venv --python 3.14 && uv pip install -r requirements.txt && uv run --no-project pytest

Creating a release with a tag such as `v0.1.0` on GitHub builds the server and the packages for Linux, Windows, macOS and
Android and attaches them. They get their version from the tag. If you only push the tag, a draft release is created.
The apps offer a release as an update as soon as it is published, is not a pre-release, and the packages are attached. Their names
have to stay the same, see `app/lib/release.dart`. A build without a tag calls itself 0.1.0, so it offers the latest release.
Android only installs an update if it is signed with the same key as before. For that, add the secrets
`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD` to the
repository.

## Limits

- Empty folders, symbolic links and file permissions are not synced. A file that is updated keeps the permissions it has on
  the device. If a link takes the place of a synced file or folder, the other devices keep what was there, and AnTaSync
  tells you.
- A shared folder cannot be inside another one, and you cannot share the whole synced folder.
- A device syncs one folder. It cannot be the whole home folder, because that contains the settings of AnTaSync with the
  key.
- A device that was paired once knows the key. Locking it out stops new access, but cannot take the key back.
  See [docs/SECURITY.md](docs/SECURITY.md).

The protocol is described in [docs/PROTOCOL.md](docs/PROTOCOL.md).

## License

[MIT](LICENSE)
