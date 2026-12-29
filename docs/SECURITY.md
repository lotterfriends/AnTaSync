# Security

## What AnTaSync protects against

The server, whoever runs it, and anyone who gets hold of its disk or backups should be able neither to read
files nor to change them unnoticed.

- The master key (256 bits, random) is created on the first device. It only goes to other devices, through a
  pairing code or encrypted after entering a [short code](#pairing-with-a-short-code), and never to the server in a form it can read. The one place where a user can also enter it is described under “The page for users”. There is no password that could be guessed.
- Contents, file names, folders, times and device names are encrypted with AES-256-GCM.
- Encrypted metadata is bound to its file and revision, chunks are bound to their content. Clients reject
  swapped, altered or outdated versions.
- The encrypted name of a device is bound to the id of the device, so that the server cannot swap names.
- File paths from the server cannot lead out of the synced folder, not even through symbolic links.
- The server stores access tokens only as SHA-256 hashes.

## Pairing with a short code

- The nine digits are random and do not contain the key. The devices use them for a key exchange (CPace) that nobody can listen in on,
  and the key of the vault goes over the server encrypted with the result.
- The server knows the first three digits, by which the devices find each other. For the other six, anyone who takes part without knowing
  them has **one guess in a million for each code**. A manipulated server can pose as either device towards the other, so it has two.
  Nobody can try codes afterwards with what they recorded.
- A code works for one try and for 10 minutes. After a wrong one, the user has to ask for a new code.
- The device in the vault shows the name of the new one, and nothing is handed over before the user agrees. Only agree if you just entered
  the code yourself, and refuse if the new device reports a problem at that moment. Do not tell the code to anyone: whoever has it can
  pick any name.
- On the other side, whoever guesses right could give the new device a vault of their own. So only enter a code for
  a server you trust.
- Someone who keeps trying numbers can use up codes of others, though not get in. The QR code works regardless.

## Shared folders

- Every shared folder has a random key of its own. Its members do not get the key of your vault, and cannot read anything else.
- **A link contains the key of the folder.** Everyone who has the link and an account on the server gets in, until it expires
  or you withdraw it. The key is behind the `#`, which browsers do not send to the server. Only send links to people you trust,
  in a way you trust.
- **An email from the server does not contain the key,** because the server would see it. Instead, you let the other person in
  after they have accepted. Compare the number that both of you see, and not by email. Without that, a manipulated server, or
  someone else who reads the email, could get in.
- Opening a link in the browser shows a page that comes from the server. A manipulated server could deliver one that reads the
  key in the link. If you copy the link into the app instead, this cannot happen.
- All members can read, change and delete everything in the folder, including older versions. Only the owner can invite others
  and remove them.
- Someone who was removed loses access to the server, together with all open links to the folder, but keeps the files and still
  knows the key. If that matters, stop sharing the folder and share it again, which creates a new key.

## What the server still sees

- The number of files, their approximate sizes, the times of changes, and IP addresses.
- Which files are kept without older versions, though not their names.
- Which vaults take part in a shared folder, who owns it, and which email addresses were invited to it. The name of the folder
  and the names that the members enter are encrypted.
- If the operator uses the admin page: the name, email and notes they wrote down for a vault. These are not encrypted, and are
  deleted together with the vault. The name and email of someone who was invited stay until they start, the invitation is
  withdrawn, or 30 days after it has expired.
- The mail server entered on the admin page, with its password. It is not encrypted, so a copy of the database or a backup
  reveals it.
- Whether two files of the same vault contain equal chunks. This does not work across vaults.

## What the server can do

- Delete data or refuse to deliver it. This is why sync is not a backup.
- Lock a vault. The operator can do this on the admin page, which is protected by a password, and
  optionally by one-time codes and passkeys. Whoever gets in can also delete vaults, but not read files.
- Show an old state to a **newly** paired device. Devices that know a newer state notice it.

## The page for users

An operator can turn on a page where users sign in with their email address and recovery key, and look at their files.

- The browser decrypts the files. The page does not send the key anywhere. The server gets a login key that is derived from it, from
  which nobody can compute the recovery key, and stores only a hash of that.
- **The page comes from the server.** Someone who controls the server can deliver another page that steals the key when it is
  entered. For everyone who does that, the promise that the server cannot read the files is weaker than in the apps. Who does
  not enter the key there is not affected.
- Signing in takes a second step: a code by email, a code from an authenticator app, or a passkey. Whoever only has the recovery key,
  or only the mailbox, does not get in. A code by email stays possible when the others are set up.
- The server learns the login key when a user signs in for the first time, and accepts no other one from then on. Until then, it cannot
  check it. Someone who can read the email of the user and knows the vault id could get in before, see storage and devices and
  delete the vault, but not read files. The right recovery key would then be refused. In that case, the operator can reset the
  sign-in on the admin page, which also signs out all browsers and voids codes that were already sent. Change the password of the mailbox first.
- **A browser that is remembered keeps the recovery key,** encrypted with a key that only the server has. When it is signed out, on
  the page or from another device, or was not used for 90 days, the server deletes that key, and what the browser has is of no use any
  more. Until then, whoever can use the browser can open the files, so do not let a shared computer remember you. Someone who
  copied the data of the browser and used it before keeps what they read, and may know the key.
- Setting up or turning off a second step does not sign out other browsers. Do that under “Devices”.
- Codes by email have 8 digits, and work once, for 15 minutes, for 5 tries, and only in the browser that asked for them. Codes from an
  authenticator app work once. After 5 wrong ones, they are refused for 15 minutes.
- The secret of the authenticator app is not encrypted on the server. It does not help without the recovery key.
- The page shows pictures, text and Markdown itself. HTML in a Markdown file is shown as text, and pictures it links to are not
  loaded. Everything else is offered as a download, because it could run scripts on the page.
- Text can be changed. The browser encrypts it before it uploads the new version.

## Links for downloads

- A link carries its own random key of 256 bits behind the `#`, which browsers do not send. The server only learns a token
  derived from it when somebody opens the link, and stores a hash of that.
- The link opens the files as they were when it was made: no later changes, no other files, and not the name of
  the folder above. The key of the vault is not in it.
- **Anybody who has the link can download the files**, also when it was forwarded, or was read along in a chat or an email. It
  also stays in the history of the browser. So let links expire, which the apps do after 7 days unless you choose otherwise, and
  withdraw those that are no longer needed.
- After the end or the withdrawal, the server delivers nothing. Whoever downloaded the files before keeps them.
- Whoever can open the link and gets at the data of the server directly could go on decrypting these files, for as long as
  the server or a backup still has them.
- **The page that decrypts comes from the server**, as with the page for users. Someone who controls the server could change
  it, and so read the files of links that are opened while it is changed. Links that nobody opens, and all other files, are not affected.
- The page never shows the files, but only offers them as downloads, because they could run scripts on it.
- The server sees which encrypted chunks belong to a link, when it ends, and when and from which IP address it is used.
- Locking out a device does not end the links it made or saw. Withdraw them if you do not trust the device any more.

## Keys for programs

- An API key gives access to the encrypted files and little else: it cannot manage devices, invites, links, shared folders or other keys.
  What a key may do is a list in the server, and everything that is not on it is refused.
- To decrypt, the program also needs the recovery key. **It opens everything and cannot be changed,** so only give it to programs
  and computers you trust. Without it, someone who finds an API key cannot read files.
- A read key cannot change anything. A write key can also change and delete files, and fill up the storage. It cannot delete older versions,
  so changes can be undone for the retention time. The exception are files whose older versions are not kept. Someone without the recovery
  key can only upload damaged versions, which the clients skip when they list the older ones.
- A key is for the whole vault with its shared folders. The server cannot limit it to a folder, because it does not know the paths.
- Keys are random (256 bits), and the server only stores their hashes. They end on the day you choose, or when you remove them.
- When a device is removed, or a browser is signed out from elsewhere, the keys it created end as well. When the operator resets the
  sign-in or changes the email address, all keys that were created on the page for users end.
- **Keys go on working when the user signs out in the browser itself,** or the browser was not used for too long. Look through the keys from
  time to time, and remove those you do not know.
- Each key can send 3,000 requests per minute, so that a program that runs wild does not slow down the server for others.

## Backups of Home Assistant

- The integration encrypts backups like any other file. The server sees their sizes and times, but not what they are.
- Home Assistant stores the master key and the access token of the vault without encryption in its folder `.storage`, as it does for all
  integrations. They are also part of its backups, so leave the encryption of backups on for all other locations. Whoever gets into Home
  Assistant can read and delete everything in the vault. That is why a vault only for backups is recommended.
- The recovery key is shown once at the setup, and passes through the browser and the connection to Home Assistant.

## Updates of the app

- The app asks GitHub for the latest release, about twice a day unless you turn it off. GitHub learns the IP address, but nothing
  about you or your vault. The sync server is never asked, because an update is a program that could read everything.
- Nothing is installed without your consent. The download has to match the size and the SHA-256 checksum that GitHub names for
  the release. This protects against damage and swapped files on the way, **not against someone who controls the repository on GitHub**.
- Android also refuses an update that is not signed with the same key as the installed app. The packages for the other systems are
  not signed.

## Deleting your data

- Deleting a file leaves its older versions on the server for the retention time (30 days by default). After that an
  encrypted note remains that the file existed, so that devices that were away for long learn about the deletion.
- “Make room” deletes all older versions and deleted files on the server at once.
- Both leave alone what a link for downloads leads to. These files stay on the server until the link expires or is withdrawn, so
  withdraw it as well if they have to go.
- “Delete all data on the server” erases the whole vault at once: files, versions, notes about deleted files, links, names of
  devices, access tokens and invites. Only its random id stays for up to an hour, until the next cleanup. The only copies left are backups that the operator of the server made.
- Every connected device can do this, also a stolen one until it is locked out. Sync does not replace a backup.

## What is out of scope

- **The devices themselves.** The files are stored there unencrypted, and the key next to them: on Linux in
  `~/.config/antasync/config.json` (readable only by the user), on Android in the private storage of the app,
  excluded from backups. Disk and phone should be encrypted.
- **Devices that were locked out** lose access to the server, together with all open pairing codes, but still know the key. If a device and its key
  fell into the hands of someone who can also get at the server data, create a new vault.
- **Long pairing code (QR code) and recovery key.** Anyone with the recovery key and the server data can read everything.
- **Connections without TLS.** The files stay encrypted, but the access token can be read on the way. The
  clients warn about this.

## Reporting a vulnerability

Please do not open a public issue. Use “Report a vulnerability” in the “Security” tab of the repository.
