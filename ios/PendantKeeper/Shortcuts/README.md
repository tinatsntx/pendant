# Keeper Notes

The standard app offers **Add to Shortcuts** when this folder contains the Apple-signed file `Keeper Notes.shortcut`. The app uses the original file without adding user information. No one should import or distribute an unsigned file.

The maintainer can make this file once on an iCloud-signed-in Mac by running `bash ios/PendantKeeper/Scripts/sign-keeper-notes.sh` from the repository root. Signing submits only the empty instructions to Apple. Never use recordings, account details or an exported live workflow. The script writes here only after successful signing and refuses to overwrite any existing file.

Before distributing a new version, check the action list on a phone with the intended Keeper build and ChatGPT installed. Use synthetic text. Confirm the workflow ends without calling ChatGPT when no meeting is available. With a suitable synthetic meeting, confirm that Ask ChatGPT starts a fresh chat and the returned text is attached to the correct conversation. The personal automation trigger is chosen separately on each phone.
