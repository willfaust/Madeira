# Turn on Memory+ (SideStore and a free Apple ID)

Memory+ is Apple's Increased Memory Limit. Without it iOS gives Madeira about half the memory, and many games close while they start. No game setting can turn it on: it depends on how your copy of Madeira was signed. SideStore 0.7.0 leaves it out on a free Apple ID, so it takes a few extra steps.

**Don't delete Madeira at any point.** Deleting it deletes your games and saves. Always install over it.

## 1. Check it

<img src="clips/17-1.webp" width="300" alt="Check it">

In Madeira open **Settings** and look at **Memory+**. If it says On, you are done.

## 2. Get GetMoreRam

<img src="clips/17-2.webp" width="300" alt="Get GetMoreRam">

Download [GetMoreRam.ipa](https://github.com/hugeBlack/GetMoreRam/releases/tag/nightly) and install it with SideStore. Already have it? Install the current one anyway: older copies can fail to sign in. It takes one of the 3 app places a free Apple ID has.

GetMoreRam is made by others, not by Madeira or SideStore. It uses your Apple ID and password to sign in to Apple, saves them in its keychain on your device, and can change your App IDs. It also asks an outside server for the device details Apple wants. If you don't want that, stop here.

## 3. Sign in

<img src="clips/17-3.webp" width="300" alt="Sign in">

In GetMoreRam's **Settings**, tap **Sign in** and use the same Apple ID that signs Madeira. Or tap **Import SideStore Account** and pick an account file exported from SideStore's settings.

## 4. Add the memory limit

<img src="clips/17-4.webp" width="300" alt="Add the memory limit">

1. Open **App IDs** and tap **Refresh**.
2. Tap Madeira's own ID. It starts with **com.willfaust.madeora** and ends with your team ID. Don't pick the ones with **JITHelper** or **MemoryHost** in the name.
3. Tap **Add Increased Memory Limit**, then **Check**.

## 5. Install Madeira again

<img src="clips/17-5.webp" width="300" alt="Install Madeira again">

In SideStore, install Madeira's **.ipa** file again, over the copy you have. **Refresh is not enough.** Open Madeira's Settings: Memory+ should now say On.

## 6. Look again after the weekly refresh

Reports disagree on whether SideStore keeps Memory+ when it refreshes. If Memory+ says Off again, do steps 4 and 5 again.

## Another way: SideInstaller

[SideInstaller](https://github.com/FrizzleM/SideInstaller) turns the memory limit on by itself when it installs Madeira. Use the same Apple ID, so it installs over your copy and not next to it. If it says a certificate already exists, choose **Use SideStore's certificate**. It is also made by others and signs in to Apple with your Apple ID and password. Use 2.7.0 or newer: it fixes a common sign-in failure.

## If it does not work

**503 Service Temporarily Unavailable**  
Your account is probably fine. Since November 20 Apple refuses sign-ins from apps that call the system "macOS" and not "Mac OS X". Install the current GetMoreRam. In iRAM+ open Settings, and under **Client Info** change `macOS;` to `Mac OS X;`.

**The data couldn't be read because it isn't in the correct format (3840)**  
Probably the same refusal, but that is not proven. Install the current GetMoreRam and sign in again. If it stays, tap **Clean Up Keychain** in its Settings, reopen it and try once more.

**It still refuses**  
Wait a few hours. Apple has also turned away about half of new sign-in identities since December 20, by SideInstaller's count.

**Memory+ is still off after installing**  
Check that you changed Madeira's own ID, not the JIT helper's, with the same Apple ID that signs Madeira, and that you installed the .ipa again and didn't only refresh.

**A second Madeira appeared**  
It was signed with another Apple ID. Your games are in the first one, so keep that one.

---
Clips marked Drawing are simplified. The first one is the real app (Madeira 0.3.23) on a simulated iPhone, with example games.

Written December 25, 2026 from the source of SideStore, GetMoreRam, iRAM+ and SideInstaller, their bug reports, and one player's report that the reinstall worked (iRAM+, iPhone 18 Pro). None of these steps has been run on a device by the Madeira team.
[All guides](README.md)
