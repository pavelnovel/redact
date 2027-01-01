<p><img src="assets/app-icon.png" width="128" height="128" alt="Redact app icon"></p>

<h1>Redact</h1>

<p>Record a video on your Mac and edit it by trimming the transcript.<br>
Cut takes, tighten pauses, clean up speech, and export without a timeline.</p>

<p><strong>Recording fork of Redact 2.1.1</strong> · macOS 14+ · Apple Silicon</p>

<p>
  <img src="https://img.shields.io/badge/Swift-f05138" alt="Swift">
  <img src="https://img.shields.io/badge/AppKit-0066cc" alt="AppKit">
  <img src="https://img.shields.io/badge/WhisperKit-0066cc" alt="WhisperKit">
  <img src="https://img.shields.io/badge/ffmpeg-007808" alt="ffmpeg">
</p>

<p><a href="#build-this-fork">Build this fork</a> · <a href="https://github.com/madebysan/redact">Original Redact project</a></p>

![Redact editing the public-domain trailer for His Girl Friday (1940): the transcript in paragraphs with a filler and one line struck out, pause chips between lines, the floating preview showing Cary Grant and Rosalind Russell, and the waveform below with the cuts marked](assets/screenshot.png)

Redact is a Mac editor for podcasts, interviews, tutorials and other spoken media. You read the transcript like a document, cut the words you don't want, and the video follows.

- Select words and press Delete, or press X to cut the whole sentence.
- Remove filler words, repeats and long pauses in one click each.
- Ask Codex or Claude Code for an edit, then approve the cuts it proposes.

## Record a video

1. Click **Record Video** or press **Command-R**. Allow camera and microphone access, choose your devices and check the preview and mic level.
2. Click **Record**. When you finish speaking, click **Stop & Edit**. Redact saves the original MOV in `~/Movies/Redact Recordings/` and opens it for transcription. If you already have a project open, the take opens in a new window.
3. Select a sentence and press **Delete**. Play the cut and export an MP4. Keep the original MOV alongside your saved work. Project files reference it.

### Use the teleprompter

In **Record Video**, turn on **Teleprompter**, paste or type your script and click **Use Script**. Redact saves it on this Mac. Click **Script…** to edit it or choose another script. Adjust the text size and background opacity above the device selectors.

**Follow Voice** uses the selected microphone with on-device Dictation on macOS 26 or later. **Timed** scrolls at your chosen words per minute and works on macOS 14 or later. Click **Record** for a three-second countdown. Click a word to pick up there, or press **Space** to pause and resume the script while the camera keeps recording. Only you see the prompt. **Stop & Edit** transcribes what you actually said.

## How it works

Record a take or import a video or audio file. Redact transcribes it on your Mac with [WhisperKit](https://github.com/argmaxinc/WhisperKit). The transcript reads as paragraphs, each with its start time in the margin, and pauses show as small length chips you can click to tighten. The preview floats in a corner and plays the edited result. Drag it aside or hide it while you read. The waveform along the bottom shows what is kept and what is cut.

You can play every change before you export it, and undo any of them. Export as MP4, MKV, WebM, M4A, MP3 or WAV, as subtitles with adjusted timing, or as an EDL or Final Cut Pro XML cut list for Premiere Pro, Final Cut Pro and DaVinci Resolve. Features, formats and preferences are in [docs/how-it-works.md](docs/how-it-works.md).

## Privacy

Recording, transcription and editing happen on your Mac. No media upload is required. The first transcription downloads a model from Hugging Face. If FFmpeg is missing, Redact offers to install it. Local builds of this fork skip upstream update checks.

Connecting an optional editing agent gives it the complete transcript, including words you cut, their timing and the edit marks. The prompt contains local exchange paths that can include your Mac username. The source media and its path stay out of the snapshot.

## Build this fork

On an Apple Silicon Mac with macOS 14 or later and Xcode 26 or later installed, run these commands in this checkout.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/build-release.sh build
open .build/release-app/Redact.app
```

The script signs this copy locally with an ad hoc signature. Launch the bundled app so macOS can request camera and microphone access. You can copy it to your Applications folder. Redact can use Homebrew's FFmpeg and FFprobe. See [recording and troubleshooting](docs/how-it-works.md#recording) for details.

---

[MIT](LICENSE). Third-party components and their licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Made by [santiagoalonso.com](https://santiagoalonso.com)
