<p align="center"><img src=".github/media/app-icon.png" width="112" alt="Takeshot app icon"></p>

<h1 align="center">Takeshot</h1>

<p align="center">
  <strong>A free screen recorder and editor for Mac.</strong><br>
  It zooms where you click, smooths the cursor and frames your camera.<br>
  Recording, editing and captions all happen on your Mac.
</p>

<p align="center">
  <a href="https://github.com/jakobsze/TakeShot/releases/latest"><img src=".github/media/button-download.svg" alt="Download for Mac"></a>
  <a href="https://takeshot.co"><img src=".github/media/button-website.svg" alt="Website: takeshot.co"></a>
</p>

<p align="center">
  <img src=".github/media/badge-macos.svg" alt="macOS 13.3 or later">
  <img src=".github/media/badge-chips.svg" alt="Apple Silicon and Intel">
</p>

![A plain screen recording, then the same recording in Takeshot with a background, a camera bubble and zooms that follow the clicks](.github/media/hero.gif)

No account, no watermark, no time limit. Nothing is uploaded unless you click Upload, which sends the
video straight to your own Google Drive or Dropbox.

## See it in 36 seconds

<img src=".github/media/takeshot-demo.gif" width="100%" alt="The Takeshot demo: automatic zooms, private details covered, an edit made by asking an AI app, and one recording in three shapes">

[Download the video in full quality](https://github.com/jakobsze/TakeShot/raw/main/.github/media/takeshot-demo.mp4) (MP4, 4 MB)

## What it does

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>Zooms that follow your clicks</strong><br>
      Added for you after you record. Move, change or delete any of them.<br><br>
      <img src=".github/media/zooms.gif" width="100%" alt="The video zooms in on a click and back out again">
    </td>
    <td width="50%" valign="top">
      <strong>Captions made on your Mac</strong><br>
      Edit the text, or cut the video by deleting words from the transcript.<br><br>
      <img src=".github/media/captions.gif" width="100%" alt="Captions appear at the bottom of a recording">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Your camera, your way</strong><br>
      Change its size, shape and corner after recording.<br><br>
      <img src=".github/media/camera.gif" width="100%" alt="Changing the size and roundness of the camera in the editor">
    </td>
    <td width="50%" valign="top">
      <strong>Backgrounds</strong><br>
      Wallpapers, colours, or your own picture or video.<br><br>
      <img src=".github/media/backgrounds.gif" width="100%" alt="Choosing a new wallpaper in the editor">
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>Blur, arrows and text</strong><br>
      Hide private details and point at what matters.<br><br>
      <img src=".github/media/blur-and-arrows.gif" width="100%" alt="Two cards are blurred, then an arrow and a note appear">
    </td>
    <td width="50%" valign="top">
      <strong>One recording, any shape</strong><br>
      Wide, square, vertical or an exact size.<br><br>
      <img src=".github/media/shapes.gif" width="100%" alt="The same recording in wide, square and vertical shapes">
    </td>
  </tr>
</table>

### Change everything on a timeline

![Selecting a zoom on the timeline and changing how close it gets](.github/media/editor.gif)

## New in 0.4.5

- **Edit with Claude or ChatGPT.** Connect an AI app and ask in plain words: "Cut the silences, zoom in where I
  click, and export it." It works on your Mac through MCP, and every edit can be undone. It's off until you turn it
  on. What the AI reads or looks at (pictures from the video, transcripts, names) is sent to that AI company; the
  recording itself stays on your Mac.
- **Find private details.** Takeshot looks for passwords, keys, card numbers, emails and phone numbers in the
  video and covers the ones you choose, also while they scroll. It can miss some, so check the result before you share it.
- **Record an iPhone or iPad** over its cable, with sound.
- **Open a video you already have** and edit it like a recording.
- **Caption styles.** Four ready-made looks, plus your own font, colours, position and animation, and the spoken
  word lit up.
- **Music that makes room for your voice.** It gets quieter while you speak.
- **Better camera.** Up to 4K if your camera can do it, and a blurred background behind you.

Everything else is in the [changelog](https://takeshot.co/changelog.html).

## Install

1. Download `Takeshot-<version>.zip` from the
   [latest release](https://github.com/jakobsze/TakeShot/releases/latest) and double-click it.
2. Drag **Takeshot.app** into your **Applications** folder.
3. Open it. The first time, macOS says it can't verify the app, because it isn't notarized by Apple.
   Click **Done**, then open **System Settings → Privacy & Security**, scroll down and click
   **Open Anyway** next to the Takeshot message, and confirm. You only need to do this once.

Later versions install themselves through **Check for Updates…** (in the menu-bar icon and the pill's ⚙︎ menu).

<details>
<summary><strong>Which permissions does it ask for, and why?</strong></summary>

<br>

| Permission | What it's for |
|---|---|
| Screen & System Audio Recording | Recording your screen and the Mac's own sound |
| Accessibility | Seeing where you click, for automatic zooms and the cursor |
| Input Monitoring | Showing the keys you press in the video |
| Camera and Microphone | Only if you record them |
| Speech Recognition | Only if you create captions |

After you allow Screen Recording, macOS may ask you to quit and reopen Takeshot.

</details>

## All features

<details>
<summary><strong>Recording</strong></summary>

- A display, a window or an area, with camera, microphone and system audio
- An iPhone or iPad connected with its cable, with sound
- Or open an MP4 or MOV you already have
- Pause, resume, restart or discard while recording
- A small recording pill you can dock to any edge or corner of the screen
- Recordings are saved to `~/Movies/Takeshot`

</details>

<details>
<summary><strong>Editing</strong></summary>

- Automatic zooms that follow your clicks, plus zooms you add yourself
- A smooth, resizable cursor in several styles
- Camera bubble, wallpapers, your own pictures and videos, rounded corners and shadows
- Text, arrows and pictures (also animated GIFs), plus blur, pixelate, solid covers and spotlight, moved and resized
  right on the preview
- Find private details in the video and cover the ones you choose
- Background music that gets quieter while you speak
- Panels you can resize
- Logo, intro and outro cards, and device frames (also your own)
- Split, cut and change the speed

</details>

<details>
<summary><strong>Captions</strong></summary>

- Made on your Mac, and you can edit, import and export them (SRT, VTT)
- Cut the video by editing the transcript
- Four ready-made styles, or your own font, colours, position and animation
- Optional speech model, downloaded once (264 MB), for better captions in 99 languages

</details>

<details>
<summary><strong>Export and sharing</strong></summary>

- MP4, MOV (including ProRes and transparent backgrounds), GIF or animated PNG
- Up to 4K at 60 fps
- Export presets
- Optional upload to your own Google Drive or Dropbox, with a link to copy

</details>

<details>
<summary><strong>AI apps</strong></summary>

- Connect Claude, ChatGPT or another app that works with MCP, in Settings → AI Apps
- Off until you turn it on; starting recordings is a separate switch
- An AI app can't delete recordings or upload anything through Takeshot

</details>

## Help and feedback

- [Guides](https://takeshot.co/guides.html): recording with sound, one window, your camera and more
- [Report a problem or suggest a feature](https://github.com/jakobsze/TakeShot/issues)
- [What's new](https://takeshot.co/changelog.html) and [privacy](https://takeshot.co/privacy.html)
- [Report a security problem](SECURITY.md) privately

Takeshot is free for everyone, also at work. If it saves you time, you can support its development.
**Using it at your company? Please consider a donation.** It isn't required, but it keeps the app going:

<a href="https://buymeacoffee.com/touchdesign"><img src="https://img.buymeacoffee.com/button-api/?text=Buy%20me%20a%20coffee&emoji=&slug=touchdesign&button_colour=FF4800&font_colour=ffffff&font_family=Poppins&outline_colour=000000&coffee_colour=ffffff" alt="Buy me a coffee" height="44"></a>

## Build from source

Needs the Xcode Command Line Tools (`xcode-select --install`).

```bash
make app       # builds and signs dist/Takeshot.app
make install   # also copies it to /Applications and launches it
```

The Makefile signs with your Developer ID or Apple Development certificate if you have one, and
falls back to ad-hoc signing otherwise (macOS then asks for permissions again after each rebuild).

## Licence

- **The app:** free to use for any purpose, including in a company and for paid client work.
- **The source code:** [PolyForm Noncommercial 1.0.0](LICENSE.md). Read it, change it and share it for noncommercial
  purposes. For commercial use of the code, ask first.

## Acknowledgements

Automatic updates use [Sparkle](https://sparkle-project.org) (MIT License). Captions use
[whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT License). Icons are from
[Tabler Icons](https://tabler.io/icons) (MIT License). Their license texts ship inside the app in
`Takeshot.app/Contents/Resources/` (`Sparkle-LICENSE.txt`, `whisper-LICENSE.txt`, `Tabler-LICENSE.txt`).

The app shown in the videos is a made-up dashboard.
