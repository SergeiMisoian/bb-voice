# BB Voice

System-wide push-to-talk dictation for macOS, powered by the voice transcription you already
have in [BB](https://getbb.app). Hold a key in any app, speak, let go — the text appears where
your cursor is. Think Wispr Flow or Spokenly, but using BB's transcriber.

<p align="center"><img src="docs/settings.png" width="560" alt="BB Voice settings"></p>

> Unofficial side project. Not affiliated with BB.

## How it works

1. A global hotkey starts recording the microphone.
2. When you stop, the audio goes to your running BB app, which transcribes it with the voice
   service you picked in **BB → Settings → AI services → Voice** (for example Codex or bb cloud).
   BB Voice has no API keys of its own.
3. The text is inserted into the focused field of any app: pasted with ⌘V (your clipboard is put
   back afterwards) or typed character by character.

## Requirements

- macOS 13 or later
- The BB desktop app, running, with a voice service available (BB → Settings → AI services → Voice)
- Command Line Tools for building: `xcode-select --install`

## Install

```sh
git clone https://github.com/SergeiMisoian/bb-voice.git
cd bb-voice
./build.sh --install
```

The app is built on your Mac and installed into `~/Applications`. On first launch the settings
window shows a setup checklist:

1. **Microphone** — click *Allow*.
2. **Accessibility** — turn **BB Voice** on in System Settings → Privacy & Security → Accessibility.
   It is needed to catch the hotkey in other apps and to insert text.
3. **BB** — should show *Connected* and the service that will transcribe.

When everything is green, a short “BB Voice is ready” note appears at the bottom of the screen.

## Use

Default hotkey: **right ⌥ Option**.

To assign **⌃⌥ Control + Option**, choose it from **Settings → Hotkey → Presets** or click
the current key, hold both modifiers together and release them. Combine any two or more of
Control, Option, Shift and Command in any order, on either side of the keyboard. A single
modifier still distinguishes left from right. To assign ⌃⌥D, press D before releasing the modifiers.

With ⌃⌥ as your hotkey, press ⌃⌥ again and release either key to stop hands-free dictation.
Using ⌃⌥D during hands-free dictation leaves the session running.

| Mode | What it does |
| --- | --- |
| Auto (default) | Hold the key and speak, release to insert. A short tap starts hands-free mode; tap again to finish. |
| Hold | Records while the key is held. |
| Toggle | Press to start, press again to finish. |

- **Esc** cancels a recording or a transcription in progress.
- If you switch apps while BB is transcribing, the text is copied to the clipboard instead of
  being typed into the wrong app.
- BB Voice briefly delays recording so you can use shortcuts such as ⌥+letter, ⌥+arrow or ⌘-click.
  If recording has already started, the extra key or click interrupts it.
- Settings include the hotkey (a single modifier including Fn, several modifiers, a combo with ⌘ or ⌃, an F-key or
  ⌥Space), mode, vocabulary hint, word replacements (`from => to`), insertion method, interface
  language (System, English or Russian), sounds, on-screen indicator, open at login.
- Menu bar: start/stop, retry a failed transcription, history of the last 20 phrases (click to
  copy), log.

## Update

```sh
git pull && ./build.sh --install
```

Without a developer certificate the app is signed ad hoc, so macOS treats every build as a new
app: `build.sh --install` removes the old Accessibility entry and BB Voice asks for access again.
If your keychain has an *Apple Development* or *Developer ID Application* certificate (Xcode can
create one when you sign in with an Apple ID), `build.sh` signs with it and access survives updates. You can
also pick one with `BBVOICE_SIGN_IDENTITY="…" ./build.sh --install`.

## Troubleshooting

| Problem | Fix |
| --- | --- |
| No menu bar icon (hidden behind the notch) | Open BB Voice again from Spotlight — the settings window opens. |
| Accessibility is on, but the status is red | Settings → *Re-request*, then turn BB Voice on again. |
| “BB is not responding” | Start the bb app. |
| “Voice input is off in BB” | BB → Settings → AI services → Voice: choose a service. |
| Nothing happens in password fields or Terminal | macOS secure input hides keys from all apps; dictation is unavailable there. |
| Fn opens emoji or Apple dictation | System Settings → Keyboard → “Press 🌐 key to” → “Do Nothing”. |

Log: `~/Library/Logs/BBVoice.log` (events and durations only, never transcript text).

## Privacy

Audio goes only to the BB app on this Mac (BB Voice refuses non-local addresses), which sends it
to the voice service you chose in BB. The last 20 transcripts are kept in BB Voice's preferences
on your Mac (menu → History → Clear history). A recording whose transcription failed stays in the
temporary folder until you retry or quit.

## Caveats

BB Voice calls BB's local endpoint `POST /api/v1/system/voice-transcription` — the same one
`bb voice transcribe` uses — and reads `GET /api/v1/system/ai-services` for the status check.
These are not a documented public API and may change with BB updates.

## Development

```sh
./build.sh                                                        # build into ./build
"build/BB Voice.app/Contents/MacOS/BBVoice" --selftest           # hotkey state machine and parsing tests
"build/BB Voice.app/Contents/MacOS/BBVoice" --transcribe a.m4a   # send a file through BB
swiftc -O Tools/make-icon.swift -o /tmp/make-icon && /tmp/make-icon Resources/AppIcon.icns
```

| File | Role |
| --- | --- |
| `Sources/Hotkey.swift` | Hotkey model and the mode state machine |
| `Sources/HotkeyMonitor.swift` | System-wide key tap on its own thread, hotkey capture |
| `Sources/DictationController.swift` | Record → transcribe → insert |
| `Sources/Recorder.swift`, `Transcriber.swift`, `Inserter.swift` | Microphone, BB client, text insertion |
| `Sources/Overlay.swift` | The recording indicator |
| `Sources/SettingsView.swift`, `AppDelegate.swift` | Settings window and menu bar |
| `Sources/L10n.swift` | English and Russian strings |

## License

[MIT](LICENSE)

---

## По-русски

**BB Voice** — диктовка в любом приложении macOS через транскрибатор BB. Держите горячую клавишу
(по умолчанию правый ⌥), говорите, отпускаете — текст вставляется туда, где стоит курсор.
Распознаёт тот сервис, что выбран в BB → Settings → AI services → Voice; своих ключей у
приложения нет.

Установка:

```sh
git clone https://github.com/SergeiMisoian/bb-voice.git
cd bb-voice
./build.sh --install
```

При первом запуске откроется список готовности: разрешите микрофон и включите BB Voice в
«Универсальном доступе». Язык интерфейса — в настройках: «Как в системе», English или «Русский».

Чтобы назначить **⌃⌥ Control + Option**, выберите его в «Горячая клавиша → Варианты» или
нажмите кнопку с текущей клавишей, зажмите Control и Option вместе и отпустите их. Можно
сочетать два и более модификатора из ⌃, ⌥, ⇧ и ⌘ в любом порядке и с любой стороны клавиатуры.
У одиночных модификаторов по-прежнему различаются левая и правая клавиши. Чтобы назначить
⌃⌥D, нажмите D до того, как отпустите модификаторы.

Если вы выбрали ⌃⌥, для завершения диктовки без удержания снова нажмите ⌃⌥ и отпустите
одну из клавиш. В этом режиме сочетание ⌃⌥D не прервёт диктовку.

После обновления (`git pull && ./build.sh --install`) «Универсальный доступ» нужно включить
заново, если у вас нет сертификата разработчика Apple. Если значок спрятан за вырезом экрана —
запустите BB Voice ещё раз через Spotlight.
