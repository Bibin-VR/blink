# How Blink for macOS works, and why

## Unlocking

Blink types the saved login password at the lock screen. The other way would be a plug-in for macOS's login system. That needs no saved password, but a bug in it could lock you out. If Blink breaks, Touch ID and the password still work.

The password is typed only while the lock screen is up, so it cannot land in another app. If macOS does not accept it, Blink stops and never tries it twice. If you start typing yourself, Blink keeps out of the way.

## Looking

A look starts when someone touches the trackpad, presses a key or opens the lid. Blink does not look by itself, because then the Mac would unlock again while its owner is still sitting there. For the same reason it waits until nobody has touched the Mac for a moment after locking.

The camera goes off once nobody has touched the locked Mac for 20 seconds, and the next touch starts it together with the screen. From cold it needs about 2 seconds for the first picture, and the screen takes more than a second of that to light up. Within the 20 seconds a look starts in 0.2 seconds. With the switch in the window off, the camera is on only during a look. After 3 failed looks Blink stops until you unlock the normal way.

Blink takes the pictures in the camera's own format and reads them in plain memory. Otherwise macOS passes every picture through the graphics chip. Once, just after the screen came on, the pictures got stuck on that way for seconds.

If no picture comes for 1 second, Blink connects to the camera again. The first picture gets 3 seconds, or 5 when the lid has just been opened, because the camera wakes up later then.

## Matching

Apple's Vision framework turns a face into 128 numbers. Two pictures match when they are at most 0.25 apart (0 is the same picture, about 1 is an unrelated face). The owner has to match twice, then blink, and match again while the eyes are shut and once they are open. Losing the face in between starts this over.

Blink keeps up to 3 scans and uses the closest one. A new scan may be at most 0.35 from the first. This keeps out scans taken in the dark, which are not safe. Tested on 287 public photos made dark, a scan like that let in about 1 stranger in 300. With the rule it was 1 in 20,000, and 87% of the scans in dim light were kept. Brightening dark pictures by software made it much worse, with 4 strangers in 10.

## Keeping the face and password

Both are in one keychain entry, so nobody can swap in another face without the password. Every scan asks for the login password first.

macOS lets only the exact build that saved the entry read it. After an update, the owner clicks Allow once and types the login password in macOS's own dialog. The scans carry over.

## The panels

`display/main.swift` is a separate program. The app sends it short messages (`cc.tovex.blink.show`), and it draws both panels as grids of small lights. Its look can change without a new build of the app, so without the Allow step.

It draws above the lock screen in a window-server space, using private SkyLight calls. The battery sits under the clock at the top right, which is where macOS 12 puts it. Later versions may need another place.

## Settings without a new build

```
defaults write cc.tovex.blink limit 0.2   # stricter matching; it can never be looser than 0.30
defaults write cc.tovex.blink dark 3      # seconds after locking until the screen is switched off
defaults write cc.tovex.blink wait 30     # seconds without a touch until the camera is switched off
```

The log is `~/Library/Logs/blink.log`. It has distances and times, and never the password or a picture.
