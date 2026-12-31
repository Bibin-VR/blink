<img src="macos/app/logo.svg" width="112" alt="Blink logo: a ring with one open eye and one shut eye">

# Blink

Blink unlocks your computer when you look at it and blink.

| | Status |
|---|---|
| Mac | Works. Used on one machine so far, a 2019 MacBook Pro with macOS 12 |
| Windows | Under development. It cannot unlock a PC yet |

![The panels that Blink draws on the lock screen](docs/panels.png)

## What it does on a Mac

Lock the Mac and the screen goes dark after about 3 seconds. When you touch the trackpad or press a key, the screen lights up and the camera looks for you for up to 10 seconds. If your face matches a saved scan and you blink, Blink types your login password at the lock screen. The camera goes off when nobody has touched the locked Mac for 20 seconds.

A small panel under the camera shows what is happening. Another one under the clock shows the battery.

Faces are read on the Mac with Apple's own software. Blink does not use the network and never saves pictures.

## Before you use it

Blink is weaker than Touch ID. A normal camera cannot sense depth, so a good video of you might get in. Asking for a blink keeps out a printed photo.

It saves your login password in the Mac's keychain, because typing the password is how it unlocks. Another program cannot read it unless you allow that in a macOS dialog.

It uses private Apple calls to recognise faces and to draw over the lock screen, so a macOS update can break it. If that happens, your password and Touch ID still work.

It needs some light, and after a restart you have to type your password.

In a test with 1,028 public photos of 79 people, the wrong person would have matched once or twice in 379,000 comparisons. Close relatives may match more easily.

## Install on a Mac

You need a Mac with a built-in camera and Apple's command line tools (`xcode-select --install`).

```
git clone https://github.com/Bibin-VR/blink.git
cd blink/macos
./build.sh
```

The Blink window opens. Allow the camera and Accessibility, then add a scan of your face in good light. "Try it" tests it without locking the Mac.

You can save 3 scans, for example one in dim light and one with glasses. Blink refuses a scan that looks too different from the first one. That mostly happens in the dark, where picture noise makes everyone look alike.

`./build.sh check` runs the self-tests without installing anything. `./build.sh remove` takes everything off again, including the saved face and password.

## Windows

The rules that decide who matches and what counts as a blink are written in C# and pass the same tests as on the Mac. The camera, the face reader and the sign-in plug-in are still missing. The plan is in [windows/README.md](windows/README.md).

## What is where

- `macos/app`: watches the lock screen, reads the camera and types the password
- `macos/display`: draws the panels on the lock screen
- `macos/DESIGN.md`: why it works the way it does
- `windows`: the Windows version

## Licence

Blink is open source under the [MIT licence](LICENSE). The logo is not covered, because it is based on the Tovex mark.
